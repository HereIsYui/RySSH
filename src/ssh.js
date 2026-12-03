import childProcess from 'node:child_process';
import { access, constants, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { passwordEnvironment } from './ssh-passwords.js';
import { checkedHost } from './store.js';
import { inspectionCommand } from './terminal-queries.js';

const QUERY_TIMEOUT_MS = 15_000;
const OUTPUT_LIMIT = 64 * 1024;
const ERROR_MESSAGES = {
  ssh_error: 'SSH 连接或认证失败。请在终端检查主机指纹、账号和网络。',
  spawn_error: '无法启动系统 SSH 客户端。',
  signal: 'SSH 查询意外中止。',
  timeout: 'SSH 查询超过 15 秒，已中止。',
  output_limit: 'SSH 查询输出超过 64 KiB，已中止。',
  cancelled: '已取消服务器检查。',
};

// OpenSSH exits with 255 for several failures. Return fixed messages because
// its diagnostics may include host addresses, account names and identity paths.
const SSH_DIAGNOSTICS = [
  [/REMOTE HOST IDENTIFICATION HAS CHANGED|^Host key for .+ has changed/m,
    '服务器的 SSH 主机指纹已变化。请通过可信渠道核对新指纹。'],
  [/^No [\w-]+ host key is known for /m,
    '尚未登记服务器的 SSH 主机指纹。请先在人工终端核对并登记。'],
  [/^Host key verification failed\./m, 'SSH 主机指纹验证失败。请在人工终端核对。'],
  [/Permission denied \([^)]+\)|Too many authentication failures|No more authentication methods to try/i,
    'SSH 认证失败。请检查登录账号及其密钥或密码。'],
  [/Could not resolve hostname /i, 'SSH 无法解析服务器名称。请检查主机名和 DNS。'],
  [/Connection refused/i, '服务器拒绝了 SSH 连接。请检查端口和 SSH 服务是否已启动。'],
  [/(?:Connection|Operation) timed out|Connection to [^\n]+ timed out/i,
    'SSH 连接超时。请检查网络和服务器连通性。'],
];

export function sshDiagnostic(text) {
  return SSH_DIAGNOSTICS.find(([pattern]) => pattern.test(text))?.[1] ?? ERROR_MESSAGES.ssh_error;
}

function queryCommand(host, action, params) {
  if (!params || typeof params !== 'object' || Array.isArray(params)) throw new Error('查询参数无效。');
  const keys = Object.keys(params).filter(key => params[key] !== undefined);
  if (action === 'inspect' && keys.length === 1 && typeof params.kind === 'string') return inspectionCommand(params.kind);
  if (action === 'disk' && keys.length === 0) return 'df -hP';
  if (action !== 'service_status' && action !== 'service_logs') throw new Error('不支持此查询或查询参数。');
  const { service } = params;
  // checkedHost validates every allowed unit against a shell-safe alphabet.
  if (!host.services.includes(service)) throw new Error('此服务未获授权。');
  if (keys.some(key => key !== 'service' && !(key === 'lines' && action === 'service_logs'))) throw new Error('查询参数无效。');
  if (action === 'service_status') {
    return `systemctl --no-pager show --property=Id,LoadState,ActiveState,SubState -- ${service}`;
  }
  const lines = params.lines === undefined ? 50 : params.lines;
  if (!Number.isInteger(lines) || lines < 1 || lines > 200) throw new Error('日志行数必须是 1 到 200 的整数。');
  return `journalctl --no-pager --output=short-iso --lines=${lines} --unit=${service}`;
}

export function sshArguments(host, command, subsystem = false, readStdin = false) {
  const args = ['-T', '-x', '-S', 'none'];
  if (!subsystem && !readStdin) args.push('-n');
  if (readStdin) args.push('-o', 'StdinNull=no');
  if (host.configFile || !host.alias) args.push('-F', host.configFile || '/dev/null');
  const options = [
    'StrictHostKeyChecking=yes', 'UpdateHostKeys=no', 'VerifyHostKeyDNS=no',
    'ControlMaster=no', 'ControlPersist=no', 'ForwardAgent=no', 'ClearAllForwardings=yes',
    'Tunnel=no', 'PermitLocalCommand=no', 'RemoteCommand=none', subsystem ? 'SessionType=subsystem' : 'SessionType=default',
    'ForkAfterAuthentication=no', 'ConnectionAttempts=1', 'ConnectTimeout=7',
    'KbdInteractiveAuthentication=no', 'LogLevel=ERROR',
  ];
  if (host.auth === 'keychain') {
    options.push('BatchMode=no', 'PubkeyAuthentication=no', 'PasswordAuthentication=yes',
      'PreferredAuthentications=password', 'NumberOfPasswordPrompts=1');
  } else {
    options.push('BatchMode=yes', 'PasswordAuthentication=no', 'PubkeyAuthentication=yes',
      'PreferredAuthentications=publickey', 'NumberOfPasswordPrompts=0');
  }
  if (host.identityFile) {
    options.push('IdentitiesOnly=yes');
    args.push('-i', host.identityFile);
  }
  for (const option of options) args.push('-o', option);
  if (host.port != null) args.push('-p', String(host.port));
  if (host.username) args.push('-l', host.username);
  args.push('--', host.alias || host.hostname, command);
  return args;
}

export async function resolveIdentityFile(host) {
  if (host.identityFile) {
    if (host.identityFile.startsWith('~/')) host.identityFile = join(homedir(), host.identityFile.slice(2));
    try {
      if (!(await stat(host.identityFile)).isFile()) throw new Error();
      await access(host.identityFile, constants.R_OK);
    } catch {
      throw new Error('指定的本机密钥文件不可读。');
    }
  }
}

/** Runs one fixed, non-interactive query on macOS using the system's OpenSSH. */
export async function runQuery(host, action, params = {}, signal) {
  host = checkedHost(host);
  const command = queryCommand(host, action, params);
  try {
    if (host.identityFile) await resolveIdentityFile(host);
  } catch (error) {
    return { host: host.name, ok: false, stdout: '', stderr: error.message, code: null, reason: 'ssh_error' };
  }
  const args = sshArguments(host, command);
  signal?.throwIfAborted();
  // Keep the query's own credentials out of argv and the MCP response.
  const env = { ...process.env, LC_ALL: 'C' };
  if (host.auth === 'keychain') Object.assign(env, passwordEnvironment(host));
  return new Promise(resolve => {
    const result = (ok, stdout, stderr, code, reason) => ({ host: host.name, ok, stdout, stderr, code, reason });
    const child = childProcess.spawn('/usr/bin/ssh', args, { env, detached: true, stdio: ['ignore', 'pipe', 'pipe'] });
    const stdout = [];
    const stderr = [];
    let received = 0;
    let stopped = null;

    function stop(reason) {
      if (stopped) return;
      stopped = reason;
      if (child.pid) {
        try {
          // A configured jump host may have spawned a child SSH process.
          process.kill(-child.pid, 'SIGKILL');
        } catch {
          child.kill('SIGKILL');
        }
      }
      child.stdout.destroy();
      child.stderr.destroy();
    }

    function collect(buffers, chunk) {
      if (stopped) return;
      received += chunk.length;
      if (received > OUTPUT_LIMIT) return stop('output_limit');
      buffers.push(chunk);
    }

    const timer = setTimeout(() => stop('timeout'), QUERY_TIMEOUT_MS);
    const cancel = () => stop('cancelled');
    signal?.addEventListener('abort', cancel, { once: true });
    if (signal?.aborted) cancel();
    child.stdout.on('data', chunk => collect(stdout, chunk));
    child.stderr.on('data', chunk => collect(stderr, chunk));
    child.once('error', () => { stopped ??= 'spawn_error'; });
    child.once('close', (code, exitSignal) => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', cancel);
      const reason = stopped || (exitSignal && 'signal');
      if (reason) return resolve(result(false, '', ERROR_MESSAGES[reason], code, reason));
      const errorText = Buffer.concat(stderr).toString();
      if (code === 255) {
        return resolve(result(false, '', sshDiagnostic(errorText), code, 'ssh_error'));
      }
      resolve(result(code === 0, Buffer.concat(stdout).toString(), errorText,
        code, code === 0 ? null : 'remote_error'));
    });
  });
}
