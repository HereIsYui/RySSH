import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { generateKeyPairSync } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import test from 'node:test';
import ssh2 from 'ssh2-streams';

const root = fileURLToPath(new URL('..', import.meta.url));
const run = promisify(execFile);
const token = 'abcd'.repeat(8);
const eventPattern = new RegExp('\\x1b\\]782;ryssh-' + token + ':([a-z_]+)\\x07', 'g');

async function connect(port, options, command = [], { cancelOnReady = false } = {}) {
  const args = ['-F', '/dev/null', '-T', '-o', 'ConnectTimeout=2', '-p', String(port),
    ...options, '--', '127.0.0.1', ...command];
  const session = run(process.execPath, ['--input-type=module', '-e', `
    import {emitConnectionEvent, runDesktopConnection} from './src/terminal-progress.js';
    emitConnectionEvent('${token}', 'connecting');
    await runDesktopConnection(JSON.parse(process.argv[1]), { ...process.env, LC_ALL: 'C' }, '${token}');
  `, JSON.stringify(args)], { cwd: root, timeout: 7000 });
  if (cancelOnReady) {
    let received = '';
    session.child.stdout.on('data', chunk => {
      received += chunk;
      if (received.endsWith(`\x1b]782;ryssh-${token}:ready\x07`)) session.child.kill('SIGTERM');
    });
  }
  const { stdout } = await session;
  return {
    events: [...stdout.matchAll(eventPattern)].map(match => match[1]).filter(event => event !== 'legacy_key_exchange'),
    output: stdout.replace(eventPattern, ''),
  };
}

test('connection milestones come from OpenSSH diagnostic events, even for a silent shell', { skip: process.platform !== 'darwin' }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-local-progress-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const sockets = new Set();
  const { privateKey } = generateKeyPairSync('rsa', {
    modulusLength: 2048, privateKeyEncoding: { type: 'pkcs1', format: 'pem' },
  });
  const server = createServer(socket => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => {});
    const stream = new ssh2.SSH2Stream({ server: true, hostKeys: { 'ssh-rsa': ssh2.utils.parseKey(privateKey) } });
    stream.on('error', () => socket.destroy());
    socket.pipe(stream).pipe(socket);
    stream.on('SERVICE_REQUEST', service => stream.serviceAccept(service));
    stream.on('USERAUTH_REQUEST', () => stream.authSuccess());
    stream.on('CHANNEL_OPEN', channel => stream.channelOpenConfirm(channel.sender, 0, 65536, 32768));
    stream.on('CHANNEL_REQUEST:0', request => {
      if (request.request !== 'shell' && request.request !== 'exec') return;
      if (request.wantReply) stream.channelSuccess(0);
      if (request.command === 'silent-fixture') return;
      if (request.request === 'exec') stream.channelData(0, 'debug1: private-remote-message\r\n');
      stream.exitStatus(0, 0);
      stream.channelEOF(0);
      stream.channelClose(0);
    });
  });
  t.after(() => {
    for (const socket of sockets) socket.destroy();
    server.close();
  });
  await new Promise((resolve, reject) => server.listen(0, '127.0.0.1', resolve).once('error', reject));
  const port = server.address().port;
  const knownHosts = join(dir, 'known_hosts');
  const publicKey = ssh2.utils.parseKey(privateKey).getPublicSSH().toString('base64');
  writeFileSync(knownHosts, `[127.0.0.1]:${port} ssh-rsa ${publicKey}\n`, { mode: 0o600 });
  const verified = ['-o', 'StrictHostKeyChecking=yes', '-o', 'UserKnownHostsFile=' + knownHosts,
    '-o', 'GlobalKnownHostsFile=/dev/null', '-o', 'HostKeyAlgorithms=ssh-rsa', '-o', 'BatchMode=yes',
    '-o', 'UpdateHostKeys=no', '-o', 'IdentityFile=none', '-o', 'IdentityAgent=none', '-l', 'fixture'];
  const expected = ['connecting', 'verifying', 'authenticating', 'starting', 'ready'];
  const shell = await connect(port, verified);
  assert.deepEqual(shell.events, expected);
  assert.equal(shell.output, '');
  const exec = await connect(port, verified, ['fixture-command']);
  assert.deepEqual(exec.events, expected);
  assert.equal(exec.output, 'debug1: private-remote-message\r\n');
  const silent = await connect(port, [...verified, '-o', 'ServerAliveInterval=1', '-o', 'ServerAliveCountMax=1'], ['silent-fixture']);
  assert.deepEqual(silent.events, [...expected, 'server_unresponsive']);
  // Only a live ready event can trigger cancellation of this silent session.
  const cancelled = await connect(port, verified, ['silent-fixture'], { cancelOnReady: true });
  assert.deepEqual(cancelled.events, expected);
  const rejected = await connect(port, [...verified.slice(0, 3), 'UserKnownHostsFile=/dev/null', ...verified.slice(4)]);
  assert.deepEqual(rejected.events, ['connecting', 'verifying', 'host_key_rejected']);
  assert.equal(rejected.output, '');
});

test('failed local socket reports a bounded connection diagnostic', { skip: process.platform !== 'darwin' }, async () => {
  const result = await connect(1, ['-o', 'BatchMode=yes']);
  assert.deepEqual(result.events, ['connecting', 'connection_refused']);
  assert.equal(result.output, '');
});
