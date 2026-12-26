import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { homedir } from 'node:os';
import { passwordEnvironment } from './ssh-passwords.js';
import { sessionKeepalive } from './ssh-keepalive.js';
import { emitConnectionEvent, runDesktopConnection } from './terminal-progress.js';
import { plainShellEvent, querySessionCommand, supportsQuerySession } from './terminal-session.js';

export async function connectTerminal(host, verify, chineseQueries = false) {
  if (!process.stdin.isTTY || !process.stdout.isTTY) throw new Error('请从自己的交互终端连接。');
  const args = host.alias ? [] : ['-F', '/dev/null'];
  if (host.configFile) args.push('-F', host.configFile);
  // Stay off multiplexed sessions so a previous login cannot skip identity checks.
  args.push('-o', 'ControlPath=none', '-o', 'ForwardAgent=no');
  const desktop = process.platform === 'darwin' && /^[0-9a-f]{32}$/.test(process.env.RYSSH_PROMPT_TOKEN ?? '');
  const usePassword = host.auth === 'keychain' && (desktop || !verify);
  args.push('-o', 'StrictHostKeyChecking=' + (usePassword && !desktop ? 'yes' : 'ask'));
  if (host.username) args.push('-l', host.username);
  if (host.port) args.push('-p', String(host.port));
  if (host.identityFile) args.push('-i', host.identityFile.replace(/^~(?=\/)/, homedir()), '-o', 'IdentitiesOnly=yes');
  if (usePassword) args.push('-o', 'PreferredAuthentications=password', '-o', 'NumberOfPasswordPrompts=1');
  let env = usePassword ? { ...process.env, ...passwordEnvironment(host) } : process.env;
  if (desktop) {
    env = { ...env, LC_ALL: 'C', SSH_ASKPASS_REQUIRE: 'force', DISPLAY: 'ryssh',
      SSH_ASKPASS: fileURLToPath(new URL('../bin/desktop-askpass.sh', import.meta.url)),
      RYSSH_LOGIN_TARGET: JSON.stringify({ ...host, services: host.services ?? [] }),
      RYSSH_PASSWORD_ACCOUNT: usePassword ? env.RYSSH_PASSWORD_ACCOUNT : '' };
  }
  const connectionToken = desktop ? env.RYSSH_CONNECTION_TOKEN : undefined;
  const reportProgress = /^[0-9a-f]{32}$/.test(connectionToken ?? '');
  if (desktop) delete env.RYSSH_CONNECTION_TOKEN;
  if (reportProgress) emitConnectionEvent(connectionToken, 'connecting');

  const destination = host.alias || host.hostname;
  args.push('--', destination);
  const { options, config } = await sessionKeepalive(host, args, env);
  let enableQueries = chineseQueries && (desktop || !verify);
  if (host.alias) enableQueries &&= supportsQuerySession(config);
  // A backgrounded alias outlives its launcher and its diagnostic reader.
  const forks = /^forkafterauthentication yes$/m.test(config);
  args.unshift(...options);
  if (enableQueries) args.unshift('-t');
  if (enableQueries) args.push(querySessionCommand(process.env.RYSSH_PROMPT_TOKEN));
  else if (desktop) process.stdout.write(`\x1b]${plainShellEvent(env.RYSSH_PROMPT_TOKEN)}\x07`);
  let result;
  if (reportProgress && !forks) {
    try { result = await runDesktopConnection(args, env, connectionToken); }
    catch (error) {
      emitConnectionEvent(connectionToken, 'failed');
      throw error;
    }
  } else {
    result = spawnSync('/usr/bin/ssh', args, { stdio: 'inherit', env });
  }
  if (result.error || result.status !== 0) {
    const hint = enableQueries && !result.sessionStarted ? '若该账户只允许默认会话，可通过原生 SSH 重新打开。' : '';
    throw new Error('SSH 会话已结束，退出码 ' + (result.status ?? result.signal ?? '?') + '。' + hint);
  }
}
