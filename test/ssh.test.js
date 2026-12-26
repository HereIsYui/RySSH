import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { runCommand, runQuery } from '../src/ssh.js';

const host = { name: '测试机', hostname: 'test.example', username: 'reader', port: 2222, services: ['web.service'] };
const spawn = childProcess.spawn;

// Replace only the SSH executable. Use real pipes, processes and exit events.
function simulateSsh(t, program = '') {
  return t.mock.method(childProcess, 'spawn', (executable, args, options) => {
    assert.equal(executable, '/usr/bin/ssh');
    assert.deepEqual(options.stdio, ['ignore', 'pipe', 'pipe']);
    return spawn(process.execPath, ['-e', program], options);
  });
}

test('direct queries use verified host keys, a fresh connection and the selected identity', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ryssh-test-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const identityFile = join(dir, 'demo identity');
  await writeFile(identityFile, 'test fixture');
  const simulated = simulateSsh(t, 'process.stdout.write("filesystem result")');
  const output = await runQuery({ ...host, identityFile }, 'disk');
  assert.deepEqual(output, { host: host.name, ok: true, stdout: 'filesystem result', stderr: '', code: 0, reason: null });
  const [,args] = simulated.mock.calls[0].arguments;
  assert.deepEqual(args.slice(-3), ['--', host.hostname, 'df -hP']);
  for (const option of ['-T', '-n', 'StrictHostKeyChecking=yes', 'ForwardAgent=no', 'ClearAllForwardings=yes',
    'BatchMode=yes', 'ControlMaster=no', 'ControlPersist=no', 'PasswordAuthentication=no', 'IdentitiesOnly=yes']) {
    assert.ok(args.includes(option), option);
  }
  for (const [flag, value] of Object.entries({ '-F': '/dev/null', '-S': 'none', '-i': identityFile, '-l': 'reader', '-p': '2222' })) {
    assert.equal(args[args.indexOf(flag) + 1], value);
  }
});

test('aliases preserve SSH config and only pass the fixed systemd queries', async t => {
  const simulated = simulateSsh(t);
  const alias = { name: '别名', alias: 'dev-box', services: ['web.service'] };
  await runQuery(alias, 'service_status', { service: 'web.service' });
  await runQuery(alias, 'service_logs', { service: 'web.service' });
  await runQuery(alias, 'service_logs', { service: 'web.service', lines: 200 });
  await runQuery({ ...alias, configFile: '/private/tmp/fixture ssh config' }, 'disk');
  const [status, logs, maximum, fromFile] = simulated.mock.calls.map(call => call.arguments[1]);
  assert.ok(!status.includes('-F'));
  assert.equal(status.at(-2), 'dev-box');
  assert.match(status.at(-1), /^systemctl .*LoadState,ActiveState,SubState -- web\.service$/);
  assert.match(logs.at(-1), /^journalctl .*--lines=50 --unit=web\.service$/);
  assert.match(maximum.at(-1), /--lines=200/);
  assert.equal(fromFile[fromFile.indexOf('-F') + 1], '/private/tmp/fixture ssh config');
  assert.equal(fromFile.at(-2), 'dev-box');
});

test('invalid or unapproved inputs fail before a process starts', async t => {
  const simulated = simulateSsh(t);
  for (const [target, action, params] of [
    [{...host, hostname: '-option'}, 'disk', {}],
    [{...host, services: ['web.service;other']}, 'service_status', { service: 'web.service;other' }],
    [host, 'service_status', { service: 'other.service' }],
    [host, 'service_logs', { service: 'web.service', lines: 201 }],
    [host, 'service_logs', { service: 'web.service', lines: '10' }],
    [host, 'service_status', {service: 'web.service', command: 'whoami'}],
    [host, 'disk', {lines: 2}],
    [host, 'custom', {}],
  ]) {
    await assert.rejects(runQuery(target, action, params));
  }
  const dir = await mkdtemp(join(tmpdir(), 'ryssh-missing-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  assert.equal((await runQuery({...host, identityFile: join(dir, 'absent')}, 'disk')).reason, 'ssh_error');
  assert.equal(simulated.mock.callCount(), 0);
});

test('password auth passes only an askpass helper and account identifier', {skip: process.platform !== 'darwin'}, async t => {
  const simulated = simulateSsh(t);
  const output = await runQuery({ ...host, auth: 'keychain' }, 'disk');
  const [, args, {env}] = simulated.mock.calls[0].arguments;
  assert.ok(output.ok);
  for (const option of ['BatchMode=no', 'StrictHostKeyChecking=yes', 'PreferredAuthentications=password', 'NumberOfPasswordPrompts=1']) {
    assert.ok(args.includes(option));
  }
  assert.equal(env.SSH_ASKPASS_REQUIRE, 'force');
  assert.ok(env.SSH_ASKPASS.endsWith('local-password-askpass.sh'));
  assert.match(env.RYSSH_PASSWORD_ACCOUNT, /^[0-9a-f]{64}$/);
  assert.ok(!args.join(' ').includes(env.RYSSH_PASSWORD_ACCOUNT));
});

test('SSH connection errors return a safe message while remote command failures preserve their status', async t => {
  const simulated = simulateSsh(t, 'process.stderr.write("/sensitive/local/identity"); process.exitCode = 255');
  const failure = await runQuery(host, 'disk');
  assert.equal(failure.reason, 'ssh_error');
  assert.equal(failure.code, 255);
  assert.ok(!JSON.stringify(failure).includes('/sensitive/local/identity'));
  assert.match(failure.stderr, /检查主机指纹、账号和网络/);
  simulated.mock.restore();
  simulateSsh(t, 'process.stderr.write("service missing"); process.exitCode = 4');
  assert.deepEqual(await runQuery(host, 'service_status', {service: 'web.service'}), {
    host: host.name, ok: false, stdout: '', stderr: 'service missing', code: 4, reason: 'remote_error',
  });
});

test('SSH 255 diagnostics identify common connection failures without returning raw details', async t => {
  const hostname = 'internal.fixture.invalid';
  const hostKeyFailure = '\nHost key verification failed.';
  const cases = [
    [`No ED25519 host key is known for ${hostname} and you have requested strict checking.${hostKeyFailure}`, /尚未登记/],
    [`WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\nOffending key in /fixture/identity:1${hostKeyFailure}`, /指纹已变化/],
    [`Host key for ${hostname} has changed and you have requested strict checking.${hostKeyFailure}`, /指纹已变化/],
    [hostKeyFailure, /指纹验证失败/],
    [`private-user@${hostname}: Permission denied (publickey,password).`, /认证失败/],
    [`ssh: Could not resolve hostname ${hostname}: Name or service not known`, /无法解析/],
    [`ssh: connect to host ${hostname} port 22: Connection refused`, /拒绝/],
    [`ssh: connect to host ${hostname} port 22: Operation timed out`, /超时/],
    [`Connection to ${hostname} port 22 timed out`, /超时/],
  ];
  for (const [diagnostic, expected] of cases) {
    const simulated = simulateSsh(t, `process.stderr.write(${JSON.stringify(diagnostic)}); process.exitCode = 255`);
    const result = await runQuery(host, 'disk');
    assert.equal(result.reason, 'ssh_error');
    assert.equal(result.code, 255);
    assert.equal(result.ok, false);
    assert.match(result.stderr, expected);
    assert.doesNotMatch(result.stderr, /internal\.fixture\.invalid|private-user|\/fixture\/identity/);
    assert.equal(simulated.mock.calls[0].arguments[2].env.LC_ALL, 'C');
    simulated.mock.restore();
  }
});

test('the combined stdout and stderr byte limit terminates the query', async t => {
  simulateSsh(t, 'process.stdout.write(Buffer.alloc(40 * 1024)); process.stderr.write(Buffer.alloc(30 * 1024)); setInterval(() => {}, 1000)');
  const failure = await runQuery(host, 'disk');
  assert.equal(failure.ok, false);
  assert.equal(failure.reason, 'output_limit');
  assert.equal(failure.stdout, '');
});

test('the total timeout terminates a silent SSH process', async t => {
  simulateSsh(t, 'setInterval(() => {}, 1000)');
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const pending = runQuery(host, 'disk');
  t.mock.timers.tick(15_001);
  const failure = await pending;
  assert.equal(failure.ok, false);
  assert.equal(failure.reason, 'timeout');
});

test('runCommand executes shell commands with cwd quoting, exit codes, truncation and timeout', async t => {
  const simulated = simulateSsh(t, 'process.stdout.write("deploy ok\\n")');
  const result = await runCommand(host, 'systemctl restart app.service', { cwd: "/srv/my'app" });
  assert.deepEqual(result, {
    host: host.name, ok: true, stdout: 'deploy ok\n', stderr: '', code: 0, reason: null, truncated: false,
  });
  const [, args] = simulated.mock.calls[0].arguments;
  assert.equal(args.at(-2), host.hostname);
  assert.equal(args.at(-1), "cd -- '/srv/my'\\''app' || exit $?\nsystemctl restart app.service");
  simulated.mock.restore();

  simulateSsh(t, 'process.stdout.write("a".repeat(200)); process.stderr.write("warn"); process.exitCode = 2');
  const capped = await runCommand(host, 'echo big', { maxOutputBytes: 64 });
  assert.equal(capped.ok, false);
  assert.equal(capped.code, 2);
  assert.equal(capped.reason, 'remote_error');
  assert.equal(capped.truncated, true);
  assert.equal(Buffer.byteLength(capped.stdout), 64);
  assert.equal(capped.stderr, 'warn');

  await assert.rejects(runCommand(host, '   '), /命令无效/);
  await assert.rejects(runCommand(host, 'ls', { timeoutMs: 500 }), /超时时间/);
});
