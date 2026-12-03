import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { homedir } from 'node:os';
import { passwordEnvironment } from './ssh-passwords.js';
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
  let enableQueries = chineseQueries && (desktop || !verify);
  let forks = false;
  if ((enableQueries || reportProgress) && host.alias) {
    const config = spawnSync('/usr/bin/ssh', ['-G', ...args, '--', destination], {
      env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 4000, maxBuffer: 1024 * 1024,
    });
    enableQueries &&= config.status === 0 && supportsQuerySession(config.stdout);
    // A backgrounded alias outlives its launcher and its diagnostic reader.
    forks = config.status === 0 && /^forkafterauthentication yes$/m.test(config.stdout);
  }
  if (enableQueries) args.push('-t');
  args.push('--', destination);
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
    const hint = enableQueries ? '若该账户只允许默认会话，可通过原生 SSH 重新打开。' : '';
    throw new Error('SSH 会话已结束，退出码 ' + (result.status ?? result.signal ?? '?') + '。' + hint);
  }
}
