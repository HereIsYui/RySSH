import assert from 'node:assert/strict';
import childProcess, { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { cliFile } from '../src/config.js';
import { inspectHost } from '../src/inspection.js';
import { openStore } from '../src/store.js';

const target = { name: '演练机', alias: 'stage', configFile: '/fixture/ssh.conf', auth: 'key', services: [] };
const begin = 'RYSSH_STATUS_V1_BEGIN', end = 'RYSSH_STATUS_V1_END';
const uptime = '运行时间：2 天 3 小时 4 分钟 5 秒。';
const load = '平均负载：1 分钟 0.20，5 分钟 0.18，15 分钟 0.16。';
const memory = '内存：共 4.00 GiB，已用 3.00 GiB（75%），可用 1.00 GiB。';
const disk = '根目录磁盘：共 20.00 GiB，已用 19.00 GiB（95%），可用 1.00 GiB。';
const missing = '内存：当前系统未提供可用的内存统计。';

test('host inspect checks the confirmed target, runs the requested fixed probe and prints Chinese JSON', t => {
  const root = mkdtempSync(join(tmpdir(), 'ryssh-inspect-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const db = openStore(root);
  db.createHosts([target]);
  db.close();
  const preload = join(root, 'preload.mjs');
  const trace = join(root, 'ssh.jsonl');
  writeFileSync(preload, `
    import cp from 'node:child_process';
    import { appendFileSync } from 'node:fs';
    const spawn = cp.spawn;
    cp.spawn = (exe, args, options) => {
      if (exe !== '/usr/bin/ssh') throw new Error('unexpected subprocess');
      appendFileSync(process.env.TRACE,JSON.stringify(args)+'\\n');
      if (process.env.EXEC_LOCAL) return spawn('/bin/sh',['-c',args.at(-1)],options);
      return spawn(process.execPath,['-e',"process.stdout.write(process.env.REPLY); process.stderr.write('private fixture detail'); process.exitCode=Number(process.env.CODE)"],options);
    };
  `);
  const run = (kind, reply = '', { expected = target, code = 0, local = '' } = {}) =>
    spawnSync(process.execPath, ['--import', preload, cliFile, 'host', 'inspect', target.name, '--kind', kind, '--expected', JSON.stringify(expected)], {
      encoding: 'utf8', env: { ...process.env, RYSSH_HOME: root, REPLY: reply, CODE: String(code), TRACE: trace, EXEC_LOCAL: local },
    });
  const frame = (...lines) => ['login banner', begin, ...lines, end, 'trailing banner'].join('\n');
  const ok = run('overview', frame(uptime, load, memory, disk), { expected: { ...target, services: ['other.service'] } });
  assert.equal(ok.status, 0, ok.stderr);
  assert.deepEqual(JSON.parse(ok.stdout), { summary: [uptime, load, memory, disk].join('\n') });
  const [args] = readFileSync(trace, 'utf8').trimEnd().split('\n').map(line => JSON.parse(line));
  assert.deepEqual(args.slice(-3, -1), ['--', 'stage']);
  assert.ok(args.includes(target.configFile));
  assert.ok(args.includes('StrictHostKeyChecking=yes'));

  for (const key of ['name','alias','configFile','auth','username','port','identityFile','hostname']) {
    assert.match(run('overview', '', { expected: { ...target, [key]: 'changed' } }).stderr, /连接资料已更改/);
  }
  assert.match(run('custom command').stderr, /不支持这个状态检查/);
  assert.equal(readFileSync(trace, 'utf8').trimEnd().split('\n').length, 1);

  assert.match(JSON.parse(run('overview', frame(uptime, load, missing, disk)).stdout).summary, /未提供可用的内存统计/);
  assert.match(run('memory', frame(missing)).stderr, /未提供可用的内存统计/);
  assert.match(run('overview', frame(uptime, load)).stderr, /没有返回完整/);
  assert.match(run('load', frame('banner: all fine')).stderr, /格式异常/);
  assert.match(run('disk', frame(disk)+'\n'+frame(disk)).stderr, /没有返回完整/);
  assert.doesNotMatch(run('disk', 'secret detail', { code: 7 }).stderr, /private fixture detail|secret detail/);
  assert.match(run('disk', '', { code: 255 }).stderr, /认证失败/);
  // Execute the *actual* POSIX command against the local OS, without SSH.
  const actual = run('disk', '', { local: '1' });
  assert.equal(actual.status, 0, actual.stderr);
  assert.match(JSON.parse(actual.stdout).summary, /^根目录磁盘：共 .+，可用 .+ GiB。$/);
});

test('cancelling a running inspection reaps its SSH subprocess', async t => {
  const spawn = childProcess.spawn;
  let ssh;
  t.mock.method(childProcess, 'spawn', (exe, args, options) => {
    assert.equal(exe, '/usr/bin/ssh');
    ssh = spawn(process.execPath, ['-e', 'setInterval(() => {}, 10000)'], options);
    return ssh;
  });
  const controller = new AbortController();
  const check = inspectHost(target, 'disk', JSON.stringify(target), controller.signal);
  assert.ok(ssh.pid);
  controller.abort();
  await assert.rejects(check, /已取消/);
  assert.equal(ssh.signalCode, 'SIGKILL');
});
