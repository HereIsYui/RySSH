import assert from 'node:assert/strict';
import { spawnSync, execFile } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import test from 'node:test';
import { openStore } from '../src/store.js';

const root = fileURLToPath(new URL('..', import.meta.url));
const exec = promisify(execFile);

test('desktop route only resolves SSH metadata for the confirmed inventory target', t => {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-route-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const db = openStore(directory);
  const expected = { name: '测试别名', alias: 'test-only', configFile: '/fixture/ssh.config', auth: 'key' };
  db.createHosts([expected]);
  db.close();
  const resolve = input => spawnSync(process.execPath, [join(root,'bin','desktop-command.js')], {
    input: JSON.stringify(input), encoding: 'utf8', env: { ...process.env, RYSSH_HOME: directory },
  });
  const result = resolve({expected});
  assert.equal(result.status, 0, result.stderr);
  const route = JSON.parse(result.stdout);
  assert.deepEqual(route.arguments.slice(-3), ['--', 'test-only', 'sh -s']);
  assert(route.arguments.includes('StdinNull=no'));
  assert(route.arguments.includes('StrictHostKeyChecking=yes'));
  assert(!route.arguments.includes('-n'));
  assert.deepEqual(route.environment, {});
  assert.match(resolve({expected: {...expected, configFile: '/fixture/changed'}}).stderr, /资料已更改/);
  assert.notEqual(resolve({expected,command:'ps'}).status, 0);
  assert.notEqual(resolve({expected:{...expected,name:'未知主机'}}).status, 0);
  assert.notEqual(resolve({expected,note:'x'.repeat(131072)}).status, 0);
});

test('native reviewed command runner preserves shell bytes, status, cancellation and bounded output', {
  skip: process.platform !== 'darwin', timeout: 30000,
}, async t => {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-native-command-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const file = join(directory, 'runner');
  const pinned = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(pinned) ? pinned : (await exec('xcrun', ['--show-sdk-path'])).stdout.trim();
  await exec('swiftc', ['-sdk', sdk, '-o', file, 'desktop/ReviewedCommandRunner.swift',
    'desktop/RemoteCommandResult.swift', 'test/fixtures/reviewed-command.swift'], { cwd: root });
  await exec(file, [], { cwd: directory, timeout: 10000 });
});
