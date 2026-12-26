import { randomUUID } from 'node:crypto';
import { constants, link, lstat, open, rename, rm } from 'node:fs/promises';
import { dirname, isAbsolute, join, posix } from 'node:path';
import { withSftp } from './transfer-ssh.js';

const BLOCK = 32 * 1024;

// Keep up to eight packets in flight. Each worker keeps one buffer and writes
// to an explicit offset, so short reads and out-of-order replies are safe.
async function copyBlocks(size, read, write, { signal, onProgress }) {
  if (!Number.isSafeInteger(size) || size < 0) throw new Error('文件大小无效。');
  signal?.throwIfAborted();
  let completed = 0;
  onProgress?.(0, size);
  let next = 0;
  let failure;
  async function worker() {
    const buffer = Buffer.allocUnsafe(BLOCK);
    while (!failure && next < size) {
      const start = next;
      const length = Math.min(size - next, BLOCK);
      next += length;
      try {
        signal?.throwIfAborted();
        let count = 0;
        while (count < length) {
          const n = await read(buffer, count, length - count, start + count);
          if (!n) throw new Error('源文件在传输期间被截短。');
          count += n;
        }
        count = 0;
        while (count < length) {
          signal?.throwIfAborted();
          const n = await write(buffer, count, length - count, start + count);
          if (!n) throw new Error('写入文件失败。');
          count += n;
        }
        completed += length;
        if (!signal?.aborted) onProgress?.(completed, size);
      } catch (error) {
        failure ??= error;
      }
    }
  }
  await Promise.all(Array.from({ length: Math.min(8, Math.ceil(size / BLOCK)) }, worker));
  if (failure) throw failure;
  signal?.throwIfAborted();
}

function kind(attrs) {
  if (attrs.isDirectory()) return 'directory';
  if (attrs.isFile()) return 'file';
  if (attrs.isSymbolicLink()) return 'symlink';
  return 'other';
}

async function list(request, directory) {
  const path = await request('realpath', directory);
  const files = await request('readdir', path);
  const entries = files.map(({ filename: name, attrs }) => {
    if (!name || name === '.' || name === '..' || /[\/\0]/.test(name)) throw new Error('服务器返回了无效文件名。');
    return { name, kind: kind(attrs), size: attrs.size ?? 0, mtime: attrs.mtime ?? 0 };
  });
  entries.sort((a, b) => Number(b.kind === 'directory') - Number(a.kind === 'directory') || a.name.localeCompare(b.name, 'zh'));
  return { path, entries };
}

async function upload(request, target, source, options) {
  const file = await open(source, constants.O_RDONLY | constants.O_NONBLOCK);
  const temp = posix.join(posix.dirname(target), '.ryssh-' + randomUUID() + '.part');
  let ownsTemp = false;
  try {
    const initial = await file.stat();
    if (!initial.isFile()) throw new Error('请选择本机普通文件。');
    const existing = await request('lstat', target).catch((error) => {
      if (error.code !== 2) throw error;
    });
    if (existing) {
      if (options.overwrite !== true) throw new Error('远端已存在同名文件，请改用其他文件名。');
      if (existing.isDirectory()) throw new Error('远端目标路径是目录，无法覆盖写入。');
    }
    const created = Math.floor(Date.now() / 1000);
    options.signal?.throwIfAborted();
    const handle = await request('open', temp, 'wx', { mode: 0o600, atime: created, mtime: created });
    ownsTemp = true;
    try {
      await copyBlocks(initial.size,
        async (...args) => (await file.read(...args)).bytesRead,
        async (buf, off, len, pos) => {
          await request('writeData', handle, buf, off, len, pos);
          return len;
        }, options);
      const final = await file.stat();
      if (final.size !== initial.size || final.mtimeMs !== initial.mtimeMs) throw new Error('源文件在上传期间已改变。');
    } finally {
      await request('close', handle);
    }
    // SFTP v3 RENAME rejects an existing destination, even if it appeared
    // after the lstat above. When overwrite is explicitly requested, use the
    // OpenSSH posix-rename extension and fall back to unlink + rename.
    options.signal?.throwIfAborted();
    if (options.overwrite === true) {
      try {
        await request('ext_openssh_rename', temp, target);
      } catch (error) {
        if (error.code !== 8 && !/not supported|unsupported|EOPNOTSUPP/i.test(error.message)) throw error;
        if (existing) await request('unlink', target);
        await request('rename', temp, target);
      }
    } else {
      await request('rename', temp, target);
    }
    ownsTemp = false;
    return { bytes: initial.size };
  } catch (error) {
    if (ownsTemp) {
      try {
        await request('unlink', temp);
      } catch {
        const failure = new Error(error.message + ' 连接恢复后请检查远端临时文件 ' + temp);
        failure.recoveryPath = temp;
        throw failure;
      }
    }
    throw error;
  } finally {
    await file.close();
  }
}

async function localIdentity(path) {
  try {
    const { dev, ino, ctimeNs } = await lstat(path, { bigint: true });
    return [dev, ino, ctimeNs / 1_000_000_000n, ctimeNs % 1_000_000_000n].join(':');
  } catch (error) {
    if (error.code === 'ENOENT') return 'missing';
    throw error;
  }
}

async function download(connect, source, target, options) {
  const original = await localIdentity(target);
  const changed = '本机目标文件已改变，请重新选择保存位置。';
  if (options.expectedLocal !== undefined && options.expectedLocal !== original) throw new Error(changed);
  if (original !== 'missing' && options.replaceLocal !== true) {
    throw new Error('本机已存在同名文件，请在保存对话框中确认替换。');
  }
  const temp = join(dirname(target), '.ryssh-' + randomUUID() + '.part');
  const file = await open(temp, 'wx', 0o600);
  try {
    const bytes = await connect(async (request) => {
      if (!(await request('stat', source)).isFile()) throw new Error('请选择远端普通文件。');
      const handle = await request('open', source, 'r');
      try {
        const initial = await request('fstat', handle);
        if (!initial.isFile()) throw new Error('请选择远端普通文件。');
        await copyBlocks(initial.size,
          (...args) => request('readData', handle, ...args),
          async (...args) => (await file.write(...args)).bytesWritten, options);
        const final = await request('fstat', handle);
        if (final.size !== initial.size || final.mtime !== initial.mtime) throw new Error('源文件在下载期间已改变。');
        return initial.size;
      } finally {
        await request('close', handle);
      }
    });
    await file.sync();
    await file.close();
    options.signal?.throwIfAborted();
    if (original === 'missing') {
      // link is exclusive even if another program creates the destination now.
      await link(temp, target).catch(error => {
        if (error.code === 'EEXIST') throw new Error(changed);
        throw error;
      });
    } else {
      if (await localIdentity(target) !== original) throw new Error(changed);
      options.signal?.throwIfAborted();
      await rename(temp, target);
    }
    return { bytes };
  } finally {
    await file.close();
    await rm(temp, { force: true });
  }
}

export async function sftpOperation(host, action, remotePath, localPath, options = {}) {
  const connect = options.connect ?? (operation => withSftp(host, operation));
  options.signal?.throwIfAborted();
  if (typeof remotePath !== 'string' || !remotePath || remotePath.includes('\0')) throw new Error('远端路径无效。');
  if (action === 'list') return connect((request) => list(request, remotePath));
  if (!['upload', 'download'].includes(action)) throw new Error('不支持此 SFTP 操作。');
  if (!posix.isAbsolute(remotePath) || remotePath.endsWith('/') || ['.', '..'].includes(posix.basename(remotePath))) {
    throw new Error('请指定完整的远端文件路径。');
  }
  if (typeof localPath !== 'string' || !isAbsolute(localPath) || localPath.includes('\0')) throw new Error('本机文件路径无效。');
  if (action === 'download') return download(connect, remotePath, localPath, options);
  return connect((request) => upload(request, remotePath, localPath, options));
}
