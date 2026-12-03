import { createInterface } from 'node:readline';
import { sftpOperation } from './sftp.js';
import { openSftp } from './transfer-ssh.js';

// One desktop file browser owns this stdio process and its SSH connection.
export async function serveSftp(host, input = process.stdin, output = process.stdout) {
  const lines = createInterface({ input, crlfDelay: Infinity });
  let active;
  let connection;

  function send(event) {
    if (!output.destroyed && !output.writableEnded) output.write(JSON.stringify(event) + '\n');
  }
  function cancel() {
    active?.controller.abort(new Error('已取消传输。'));
  }
  function finish() {
    cancel();
    lines.close();
  }
  output.on('error', finish);

  async function run(message, signal) {
    const { id, action, remote, local } = message;
    let lastUpdate = 0;
    function onProgress(bytes, total) {
      const now = performance.now();
      if (bytes > 0 && bytes < total && now - lastUpdate < 100) return;
      lastUpdate = now;
      send({ id, type: 'progress', bytes, total });
    }
    async function connect(operation) {
      if (connection?.signal.aborted) {
        await connection.close().catch(() => {});
        connection = undefined;
      }
      signal.throwIfAborted();
      connection ??= await openSftp(host, signal);
      // Let outstanding packets finish so uploads can remove their temporary
      // file. A stalled server must not keep a cancelled window open forever.
      let shutdown;
      function stopStalledConnection() {
        shutdown = setTimeout(() => connection.terminate(signal.reason), 3000);
      }
      signal.addEventListener('abort', stopStalledConnection, { once: true });
      try {
        signal.throwIfAborted();
        return await operation(connection.request);
      } finally {
        signal.removeEventListener('abort', stopStalledConnection);
        clearTimeout(shutdown);
      }
    }

    try {
      const result = await sftpOperation(host, action, remote, local, {
        connect, onProgress, signal, replaceLocal: message.replaceLocal === true, expectedLocal: message.expectedLocal,
      });
      send({ id, type: 'result', result });
    } catch (error) {
      // Surface a cleanup failure even when the original request was cancelled.
      const cancelled = signal.aborted && !error.recoveryPath && error === signal.reason;
      send({ id, type: 'error', message: error.message, cancelled });
    } finally {
      active = undefined;
    }
  }

  try {
    for await (const line of lines) {
      let message;
      try {
        message = JSON.parse(line);
        if (typeof message?.id !== 'string' || !message.id) throw new Error('请求缺少标识。');
        if (message.action === 'cancel') {
          if (active?.id === message.id) cancel();
          continue;
        }
        if (active) throw new Error('上一个 SFTP 操作仍在进行。');
        const controller = new AbortController();
        active = { id: message.id, controller, done: run(message, controller.signal) };
      } catch (error) {
        send({ id: message?.id ?? '', type: 'error', message: error.message, cancelled: false });
      }
    }
  } finally {
    finish();
    await active?.done;
    await connection?.close().catch(() => {});
    output.off('error', finish);
  }
}
