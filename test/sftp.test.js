import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, lstatSync, renameSync, writeFileSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, readdir, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { PassThrough } from 'node:stream';
import test from 'node:test';
import streams from 'ssh2-streams';
import { serveSftp } from '../src/sftp-session.js';
import { sftpOperation } from '../src/sftp.js';

const host = { name: 'SFTP 测试', alias: 'fixture', configFile: '/test-only/config', services: [] };
const executable = ['/usr/libexec/sftp-server', '/usr/lib/openssh/sftp-server'].find(existsSync);
const spawn = childProcess.spawn;

test('OpenSSH SFTP subsystem round-trips binary and empty files, with Unicode and no clobber', { skip: !executable }, async (t) => {
  const dir = await mkdtemp(join(tmpdir(), 'ryssh-sftp-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const remote = join(dir, '远端 文件夹');
  await mkdir(remote);
  let deniedRequest;
  const fixture = t.mock.method(childProcess, 'spawn', (bin, args, options) => {
    assert.equal(bin, '/usr/bin/ssh');
    assert.deepEqual(args.slice(-3), ['--', 'fixture', 'sftp']);
    for (const arg of ['StrictHostKeyChecking=yes', 'ForwardAgent=no', 'SessionType=subsystem', '/test-only/config']) {
      assert.ok(args.includes(arg));
    }
    assert.ok(!args.includes('-n'));
    const flags = deniedRequest ? ['-P', deniedRequest] : [];
    return spawn(executable, [...flags, '-d', remote], options);
  });
  const name = '版本 1; 中文[正式].bin';
  const target = join(remote, name);
  const source = join(dir, '源文件');
  const output = join(dir, '下载 文件');
  const data = randomBytes(1_052_777);
  await writeFile(source, data);
  const uploaded = await sftpOperation(host, 'upload', target, source);
  assert.equal(uploaded.bytes, data.length);
  assert.deepEqual(await readFile(target), data);
  await symlink(name, join(remote, '链接'));
  await mkdir(join(remote, '子目录'));
  const list = await sftpOperation(host, 'list', '.');
  assert.ok(list.path.endsWith('/远端 文件夹'));
  assert.deepEqual(list.entries.map((entry) => entry.kind).sort(), ['directory', 'file', 'symlink']);
  const entry = list.entries.find((item) => item.name === name);
  assert.equal(entry.size, data.length);
  assert.ok(entry.mtime > 0);

  await writeFile(source, '');
  await assert.rejects(sftpOperation(host, 'upload', target, source), /已存在/);
  assert.deepEqual(await readFile(target), data);
  const replacedData = Buffer.from('updated deployment artifact');
  await writeFile(source, replacedData);
  assert.equal((await sftpOperation(host, 'upload', target, source, { overwrite: true })).bytes, replacedData.length);
  assert.deepEqual(await readFile(target), replacedData);
  await assert.rejects(sftpOperation(host, 'upload', join(remote, '子目录'), source, { overwrite: true }), /目录/);
  await writeFile(source, data);
  assert.equal((await sftpOperation(host, 'upload', target, source, { overwrite: true })).bytes, data.length);
  await writeFile(source, '');
  assert.equal((await sftpOperation(host, 'upload', join(remote, '空'), source)).bytes, 0);
  assert.equal((await sftpOperation(host, 'download', target, output)).bytes, data.length);
  assert.deepEqual(await readFile(output), data);
  assert.equal((await sftpOperation(host, 'download', join(remote, '空'), output, { replaceLocal: true })).bytes, 0);
  assert.equal((await readFile(output)).length, 0);
  await assert.rejects(sftpOperation(host, 'download', target, output), /已存在/);

  await writeFile(output, 'existing contents');
  await assert.rejects(sftpOperation(host, 'download', join(remote, '不存在'), output, { replaceLocal: true }));
  assert.equal(await readFile(output, 'utf8'), 'existing contents');
  const approved = lstatSync(output, { bigint: true });
  const token = [approved.dev, approved.ino, approved.ctimeNs / 1_000_000_000n, approved.ctimeNs % 1_000_000_000n].join(':');
  // Replace the selected file during the transfer, then retry using the old consent.
  const replacement = join(dir, 'replacement');
  await writeFile(replacement, 'new user file');
  await assert.rejects(sftpOperation(host, 'download', target, output, {
    expectedLocal: token, replaceLocal: true,
    onProgress(bytes) { if (bytes === 0) renameSync(replacement, output); },
  }), /重新选择保存位置/);
  await assert.rejects(sftpOperation(host, 'download', target, output, {
    expectedLocal: token, replaceLocal: true,
  }), /重新选择保存位置/);
  assert.equal(await readFile(output, 'utf8'), 'new user file');
  await assert.rejects(sftpOperation(host, 'download', target, output, {
    replaceLocal: true,
    onProgress(bytes) { if (bytes === 0) writeFileSync(output, 'user edits to same inode'); },
  }), /重新选择保存位置/);
  assert.equal(await readFile(output, 'utf8'), 'user edits to same inode');
  const lateTarget = join(dir, 'appeared during download');
  await assert.rejects(sftpOperation(host, 'download', target, lateTarget, {
    expectedLocal: 'missing', replaceLocal: true,
    onProgress(bytes) { if (bytes === 0) writeFileSync(lateTarget, 'later arrival'); },
  }), /重新选择保存位置/);
  assert.equal(await readFile(lateTarget, 'utf8'), 'later arrival');
  await writeFile(output, 'existing contents');
  await assert.rejects(sftpOperation(host, 'upload', join(remote, '无文件'), dir), /普通文件/);
  await writeFile(source, data);
  deniedRequest = 'write';
  await assert.rejects(sftpOperation(host, 'upload', join(remote, '失败'), source));
  assert.ok(!existsSync(join(remote, '失败')));
  deniedRequest = 'read';
  await assert.rejects(sftpOperation(host, 'download', target, output, { replaceLocal: true }));
  assert.equal(await readFile(output, 'utf8'), 'existing contents');
  deniedRequest = undefined;
  const collision = join(remote, '并发目标');
  const concurrent = await Promise.allSettled([
    sftpOperation(host, 'upload', collision, source),
    sftpOperation(host, 'upload', collision, source),
  ]);
  assert.equal(concurrent.filter(({ status }) => status === 'fulfilled').length, 1);
  assert.deepEqual(await readFile(collision), data);
  assert.ok(!(await readdir(remote)).some((item) => item.startsWith('.ryssh-')));
  assert.ok(!(await readdir(dir)).some((item) => item.startsWith('.ryssh-')));
  assert.ok(fixture.mock.callCount() >= 8);
});

test('SSH disconnect before SFTP negotiation returns an actionable error', async (t) => {
  t.mock.method(childProcess, 'spawn', (_bin, _args, options) => spawn(process.execPath, ['-e',
    'process.stderr.write("Host key verification failed.\\n"); process.exitCode = 255;'], options));
  await assert.rejects(sftpOperation(host, 'list', '.'), /指纹/);
});

test('file browser reuses one connection, reports confirmed bytes, cancels cleanly and reconnects', { skip: !executable, timeout: 15000 }, async (t) => {
  const dir = await mkdtemp(join(tmpdir(), 'ryssh-sftp-session-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const remote = join(dir, 'remote');
  await mkdir(remote);
  const source = join(dir, 'source');
  const target = join(remote, '远端文件');
  const destination = join(dir, 'existing');
  const bytes = randomBytes(2 * 1024 * 1024 + 17);
  await writeFile(source, bytes);
  await writeFile(destination, 'original');
  const children = [];
  t.mock.method(childProcess, 'spawn', (_bin, args, options) => {
    assert.ok(args.includes('ServerAliveInterval=30'));
    const child = spawn(executable, ['-d', remote], options);
    children.push(child);
    return child;
  });

  // Slow write acknowledgements reveal intermediate progress and let us
  // cancel during the transfer without contacting any host.
  const writeData = streams.SFTPStream.prototype.writeData;
  t.mock.method(streams.SFTPStream.prototype, 'writeData', function (...args) {
    const callback = args.pop();
    return writeData.call(this, ...args, (...response) => setTimeout(() => callback(...response), 20));
  });
  const input = new PassThrough();
  const output = new PassThrough();
  const events = createInterface({ input: output })[Symbol.asyncIterator]();
  const session = serveSftp({ name: 'SFTP fixture', hostname: '127.0.0.1' }, input, output);
  t.after(async () => { input.end(); await session; output.end(); });

  function send(message) { input.write(JSON.stringify(message) + '\n'); }
  async function receive() {
    const line = await events.next();
    assert.equal(line.done, false);
    return JSON.parse(line.value);
  }
  async function operation(request, cancelAtStart = false) {
    send(request);
    const progress = [];
    while (true) {
      const event = await receive();
      assert.equal(event.id, request.id);
      if (event.type !== 'progress') return { progress, event };
      assert.equal(event.total, bytes.length);
      progress.push(event.bytes);
      if (cancelAtStart && progress.length === 1) send({ id: request.id, action: 'cancel' });
    }
  }

  const list = { id: 'list', action: 'list', remote: '.' };
  const up = { id: 'up', action: 'upload', remote: target, local: source };
  const down = { id: 'down', action: 'download', remote: target, local: destination, replaceLocal: true };
  assert.deepEqual((await operation(list)).event.result.entries, []);
  assert.equal((await operation(up, true)).event.cancelled, true);
  assert.deepEqual(await readdir(remote), []);
  const success = await operation(up);
  assert.deepEqual(success.event.result, { bytes: bytes.length });
  assert.equal(success.progress[0], 0);
  assert.equal(success.progress.at(-1), bytes.length);
  assert.ok(success.progress.some(count => count > 0 && count < bytes.length));
  assert.deepEqual(success.progress, success.progress.toSorted((a, b) => a - b));
  assert.equal((await operation(list)).event.result.entries[0].size, bytes.length);

  assert.match((await operation({ ...down, expectedLocal: 'missing' })).event.message, /重新选择保存位置/);
  assert.equal((await operation(down, true)).event.cancelled, true);
  assert.equal(await readFile(destination, 'utf8'), 'original');
  assert.ok(!(await readdir(dir)).some(name => name.startsWith('.ryssh-')));
  assert.deepEqual((await operation(down)).event.result, { bytes: bytes.length });
  assert.deepEqual(await readFile(destination), bytes);
  assert.equal(children.length, 1);

  await writeFile(destination, 'previous');
  send(down);
  assert.equal((await receive()).type, 'progress');
  const disconnected = once(children[0], 'close');
  children[0].kill('SIGKILL');
  await disconnected;
  let interrupted = await receive();
  while (interrupted.type === 'progress') interrupted = await receive();
  assert.equal(interrupted.id, down.id);
  assert.equal(interrupted.type, 'error');
  assert.equal(await readFile(destination, 'utf8'), 'previous');
  assert.ok(!(await readdir(dir)).some(name => name.startsWith('.ryssh-')));
  assert.deepEqual((await operation(down)).event.result, { bytes: bytes.length });
  assert.deepEqual(await readFile(destination), bytes);
  assert.equal((await operation(list)).event.result.entries.length, 1);
  assert.equal(children.length, 2);

  send({ ...up, id: 'close-during-upload', remote: join(remote, 'unfinished') });
  assert.equal((await receive()).type, 'progress');
  input.end();
  await session;
  assert.deepEqual(await readdir(remote), ['远端文件']);
  assert.equal(children[1].exitCode, 0);
});
