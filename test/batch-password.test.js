import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { cpSync, existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { openStore } from '../src/store.js';
import { passwordAccount } from '../src/ssh-passwords.js';

const root = fileURLToPath(new URL('..', import.meta.url));

test('credential compare-and-set rechecks remote account and identity metadata while preserving unrelated edits', (t) => {
  const tmp = mkdtempSync(join(tmpdir(), 'ryssh-batch-pass-'));
  const home = join(tmp, 'inventory');
  const store = openStore(home);
  t.after(() => { store.close(); rmSync(tmp, { recursive: true, force: true }); });
  const expected = { name: 'fixture', hostname: 'db.invalid', username: 'demo', port: 22, auth: 'key' };
  store.putHost(expected);
  const invoke = (apply) => execFileSync(process.execPath, [join(root, 'bin/ryssh.js'), 'host', 'password-target',
    expected.name, '--hostname', expected.hostname, '--user', expected.username, '--port', '22', '--auth', expected.auth,
    ...(apply ? ['--apply'] : [])], { encoding: 'utf8', env: { ...process.env, RYSSH_HOME: home } }).trim();
  assert.equal(invoke(false), 'eligible');
  for (const edit of [{ username: 'newuser' }, { hostname: 'other.invalid' }, { port: 2022 },
    { keyLabel: 'configured key' }, { identityFile: '/fixture/key' }]) {
    store.putHost({ ...expected, ...edit });
    assert.equal(store.passwordTarget(expected, true), 'changed');
    assert.equal(store.listHosts()[0].auth, 'key');
  }
  store.putHost({ name: expected.name, alias: 'fixture-alias' });
  assert.equal(store.passwordTarget(expected, true), 'changed');
  store.putHost({ ...expected, services: ['my.service'] });
  assert.equal(invoke(true), 'ready');
  assert.equal(store.passwordTarget(expected, false), 'changed');
  assert.equal(store.passwordTarget({ ...expected, auth: 'keychain' }, true), 'ready');
  assert.deepEqual(store.listHosts()[0].services, ['my.service']);
  assert.equal(store.listHosts()[0].auth, 'keychain');
  store.removeHost(expected.name);
  assert.equal(store.passwordTarget(expected, true), 'changed');
});

const accountFor = (hostname) => passwordAccount({ hostname, username: 'batch', auth: 'keychain' });

test('IPv6 credentials use a fresh namespace for scoped addresses, folding only address digits', (t) => {
  const previous = (hostname) => createHash('sha256').update(JSON.stringify(['batch', hostname.toLowerCase(), 22])).digest('hex');
  for (const host of ['EXAMPLE.invalid', '2001:DB8::A']) assert.equal(accountFor(host), previous(host));
  assert.notEqual(accountFor('fe80::abcd%EN0'), accountFor('fe80::abcd%en0'));
  for (const zone of ['en0', 'EN0']) {
    assert.notEqual(accountFor('fe80::abcd%' + zone), previous('fe80::abcd%' + zone));
    assert.equal(accountFor('FE80::ABCD%' + zone), accountFor('fe80::abcd%' + zone));
  }
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-scope-'));
  const db = openStore(join(dir, 'state'));
  t.after(() => { db.close(); rmSync(dir, { recursive: true, force: true }); });
  const seen = { name: 'fixture', hostname: 'FE80::ABCD%en0', username: 'batch', auth: 'key' };
  db.putHost({ ...seen, hostname: 'fe80::abcd%EN0' });
  assert.equal(db.passwordTarget(seen), 'changed');
  assert.equal(db.passwordTarget(seen, true), 'changed');
  assert.equal(db.listHosts()[0].auth, 'key');
  db.putHost({ ...seen, hostname: 'fe80::abcd%en0' });
  assert.equal(db.passwordTarget(seen, true), 'ready');
});

test('native password batch encrypts passwords and preserves shared logins on retries and cancellation', {
  skip: process.platform !== 'darwin',
}, (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-native-pass-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bundle = join(dir, 'Test.app', 'Contents');
  const runtime = join(bundle, 'Resources', 'runtime');
  const executable = join(bundle, 'MacOS', 'RySSH');
  mkdirSync(join(bundle, 'MacOS'), { recursive: true });
  mkdirSync(runtime, { recursive: true });
  for (const name of ['src', 'bin', 'package.json']) cpSync(join(root, name), join(runtime, name), { recursive: true });
  symlinkSync(join(root, 'node_modules'), join(runtime, 'node_modules'));
  const fallback = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(fallback) ? fallback : execFileSync('xcrun', ['--show-sdk-path'], { encoding: 'utf8' }).trim();
  execFileSync('swiftc', ['-sdk', sdk, '-o', executable, 'desktop/Workspace.swift', 'desktop/ServerInspection.swift', 'desktop/RemoteCommandResult.swift', 'desktop/ReviewedCommandRunner.swift',
    'desktop/BatchPasswordStore.swift', 'desktop/AIKeyVault.swift', 'desktop/SSHCredentialCommand.swift', 'desktop/NativePanels.swift', 'test/fixtures/batch-password.swift'], { cwd: root });
  execFileSync(executable, ['FE80::ABCD%en0', 'FE80::ABCD%EN0', '2001:DB8::A'].map(accountFor));
  const cli = join(runtime, 'bin/ryssh.js');
  const env = { ...process.env, RYSSH_HOME: join(dir, 'inventory') };
  const command = (args, input) => spawnSync(process.execPath, [cli, ...args], { env, input, encoding: 'utf8' });
  const args = ['host', 'add', '测试主机', '--hostname', 'demo.invalid', '--user', 'batch', '--auth', 'password', '--password-stdin'];
  const secret = '  fixture-password 中文  ';
  const saved = command(args, secret);
  assert.equal(saved.status, 0, saved.stderr);
  assert.ok(!saved.stdout.includes(secret));
  assert.ok(!command(['host', 'list']).stdout.includes(secret));
  assert.notEqual(command(args, 'another').status, 0);
  const route = {
    ...env, RYSSH_PASSWORD_ACCOUNT: accountFor('demo.invalid'),
    RYSSH_CREDENTIAL_HELPER: executable, RYSSH_PASSWORD_PROMPT: "batch@demo.invalid's password:",
  };
  const askpass = (prompt, extra = {}) => spawnSync(join(runtime, 'bin/local-password-askpass.sh'), [prompt], {
    env: { ...route, ...extra }, encoding: 'utf8',
  });
  assert.equal(askpass(route.RYSSH_PASSWORD_PROMPT + ' ').stdout, secret + '\n');
  assert.equal(askpass(route.RYSSH_PASSWORD_PROMPT, { SSH_ASKPASS_PROMPT: 'confirm' }).status, 1);
  assert.equal(askpass("wrong@demo.invalid's password:").status, 1);
  assert.notEqual(command(['host', 'update', '测试主机', '--port', '444', '--password-stdin'], 'invalid\nvalue').status, 0);
  assert.equal(JSON.parse(command(['host', 'list']).stdout)[0].port, undefined);
  assert.equal(command(['host', 'password', '测试主机', '--forget']).status, 0);
  assert.equal(askpass(route.RYSSH_PASSWORD_PROMPT).status, 1);
});
