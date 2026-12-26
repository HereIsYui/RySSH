import childProcess from 'node:child_process';
import { once } from 'node:events';
import { access, constants, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import streams from 'ssh2-streams';
import { passwordEnvironment } from './ssh-passwords.js';
import { sessionKeepalive } from './ssh-keepalive.js';
import { sshArguments, sshDiagnostic } from './ssh.js';
import { checkedHost } from './store.js';

const statusMessages = new Map([
  [2, '远端文件或目录不存在。'],
  [3, '远端账号没有执行该文件操作的权限。'],
  [4, '服务器未能完成 SFTP 文件操作。'],
  [8, '服务器不支持此 SFTP 操作。'],
]);

function sshError(code, details) {
  if (/subsystem request failed|subsystem not found/i.test(details)) {
    return new Error('服务器未提供 SFTP 子系统。');
  }
  if (code === 255) return new Error(sshDiagnostic(details));
  return new Error('SFTP 连接已中断，SSH 退出状态 ' + (code ?? '未知') + '。');
}

export async function openSftp(host, openingSignal) {
  openingSignal?.throwIfAborted();
  host = checkedHost(host);
  if (host.identityFile) {
    if (host.identityFile.startsWith('~/')) host.identityFile = join(homedir(), host.identityFile.slice(2));
    const file = await stat(host.identityFile);
    if (!file.isFile()) throw new Error('指定的 SSH 密钥不是普通文件。');
    await access(host.identityFile, constants.R_OK);
  }
  const env = { ...process.env, LC_ALL: 'C' };
  if (host.auth === 'keychain') Object.assign(env, passwordEnvironment(host));
  const args = sshArguments(host, 'sftp', true);
  const { options } = await sessionKeepalive(host, args, env, openingSignal);
  openingSignal?.throwIfAborted();
  const child = childProcess.spawn('/usr/bin/ssh', [...options, ...args], {
    env, stdio: ['pipe', 'pipe', 'pipe'],
  });
  const client = new streams.SFTPStream();
  const aborted = new AbortController();
  const { signal } = aborted;
  let finishing = false;
  let details = Buffer.alloc(0);
  let pending = 0;
  let idle;
  function terminate(reason) {
    aborted.abort(reason);
    child.kill('SIGKILL');
  }
  function watch() {
    if (idle) idle.refresh();
    else idle = setTimeout(() => terminate(new Error('SFTP 连接 60 秒没有响应。')), 60_000);
  }
  function stopWatch() {
    clearTimeout(idle);
    idle = undefined;
  }
  const closed = new Promise((resolve) => {
    child.once('close', (code) => {
      stopWatch();
      if (!finishing) aborted.abort(sshError(code, details.toString()));
      resolve(code);
    });
  });
  child.stderr.on('data', (chunk) => {
    if (details.length < 8192) details = Buffer.concat([details, chunk.subarray(0, 8192 - details.length)]);
  });
  child.once('error', () => aborted.abort(new Error('无法启动系统 SSH。')));
  child.stdin.on('error', () => aborted.abort(new Error('SFTP 连接写入失败。')));
  client.on('error', () => terminate(new Error('服务器返回了无效的 SFTP 数据。')));
  child.stdout.on('data', () => idle?.refresh());

  async function request(method, ...args) {
    signal.throwIfAborted();
    if (++pending === 1) watch();
    try {
      return await new Promise((resolve, reject) => {
        const cancel = () => reject(signal.reason);
        signal.addEventListener('abort', cancel, { once: true });
        try {
          client[method](...args, (error, value) => {
            signal.removeEventListener('abort', cancel);
            if (error) {
              const message = statusMessages.get(error.code);
              reject(message ? Object.assign(new Error(message), { code: error.code }) : error);
            } else resolve(value);
          });
        } catch (error) {
          signal.removeEventListener('abort', cancel);
          reject(error);
        }
      });
    } finally {
      if (--pending === 0) stopWatch();
    }
  }

  async function close() {
    finishing = true;
    stopWatch();
    client.unpipe(child.stdin);
    child.stdin.end();
    const shutdown = setTimeout(() => child.kill('SIGKILL'), 3000);
    const code = await closed;
    clearTimeout(shutdown);
    client.destroy();
    if (code === 255) throw sshError(code, details.toString());
    if (code !== 0) throw signal.reason ?? sshError(code, details.toString());
  }

  const cancelOpening = () => terminate(openingSignal.reason);
  openingSignal?.addEventListener('abort', cancelOpening, { once: true });
  try {
    watch();
    const ready = once(client, 'ready', { signal });
    child.stdout.pipe(client);
    client.pipe(child.stdin);
    if (openingSignal?.aborted) cancelOpening();
    await ready;
  } catch (error) {
    await close();
    throw signal.reason ?? error;
  } finally {
    openingSignal?.removeEventListener('abort', cancelOpening);
    stopWatch();
  }
  return { request, close, terminate, signal };
}

export async function withSftp(host, operation) {
  const connection = await openSftp(host);
  let result;
  try {
    result = await operation(connection.request);
  } catch (error) {
    // Keep the original operation error, including any remote recovery path.
    await connection.close().catch(() => {});
    throw error;
  }
  await connection.close();
  return result;
}
