import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { openStore } from '../src/store.js';

// Use a real stdio server in the bound working directory; only replace SSH I/O.
async function fakeQuery(host, action, params) {
  if (host.name === '生产-离线') throw Error('internal-connection-details');
  const active = globalThis.active = (globalThis.active ?? 0) + 1;
  try {
    if (params.service === 'wait.service') {
      const { writeFileSync, existsSync } = await import('node:fs');
      writeFileSync('started-' + host.name, '');
      const deadline = Date.now() + 5000;
      while (!existsSync('release') && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 10));
      }
    }
    await new Promise((resolve) => setTimeout(resolve, 3));
    const stdout = action === 'service_logs'
      ? '早期记录\n' + '日志'.repeat(15000) + '\n最新日志 password=a-test-secret token=another-test-secret'
      : JSON.stringify({ active, action, params });
    return { ok: true, stdout, stderr: '', code: 0, reason: null };
  } finally {
    globalThis.active--;
  }
}

test('stdio tools isolate bindings, paginate batches and reload group membership', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-mcp-'));
  const project = join(dir, '项目 A');
  mkdirSync(project);
  const home = join(dir, 'inventory');
  const db = openStore(home);
  const client = new Client({ name: 'ryssh-test-client', version: '1.0' });
  const call = async (name, args = {}) => {
    const result = await client.callTool({ name, arguments: args });
    return { failed: Boolean(result.isError), data: JSON.parse(result.content[0].text) };
  };
  try {
    const testing = Array.from({ length: 13 }, (_, i) => '测试-' + String(i).padStart(2, '0'));
    for (const name of [...testing, '生产-离线', '其他项目']) {
      db.putHost({ name, hostname: 'private.example', username: 'privateuser', services: ['api.service'] });
    }
    db.setGroup('测试组', testing);
    db.setGroup('生产组', ['生产-离线']);
    db.setGroup('私有组', ['其他项目', testing[0]]);
    db.bindProject(project, ['测试组', '生产组']);

    const mcp = new URL('../src/mcp.js', import.meta.url).href;
    const transport = new StdioClientTransport({
      command: process.execPath, cwd: project, env: { RYSSH_HOME: home },
      args: ['--input-type=module', '-e',
        'import { startMcp } from ' + JSON.stringify(mcp) + '; await startMcp({query:' + fakeQuery.toString() + '})'],
      stderr: 'pipe',
    });
    await client.connect(transport);
    const { tools } = await client.listTools();
    assert.deepEqual(tools.map(({ name }) => name).sort(), [
      'disk_usage', 'list_servers', 'run_command', 'service_logs', 'service_status',
      'sftp_download', 'sftp_list', 'sftp_upload',
    ]);
    const readOnlyTools = new Set(['disk_usage', 'list_servers', 'service_logs', 'service_status', 'sftp_list']);
    for (const tool of tools) {
      assert.equal(Boolean(tool.annotations.readOnlyHint), readOnlyTools.has(tool.name), tool.name);
    }
    const list = (await call('list_servers')).data;
    assert.equal(list.total, 14);
    assert.deepEqual(list.servers.find((s) => s.name === testing[0]),
      { name: testing[0], services: ['api.service'], groups: ['测试组'] });
    assert.doesNotMatch(JSON.stringify(list), /private|其他项目|私有组/);

    assert.equal((await call('disk_usage', { hosts: [testing[0], '其他项目'] })).failed, true);
    const typo = await client.callTool({ name: 'disk_usage', arguments: { host: testing[0] } });
    assert.equal(typo.isError, true);
    assert.equal((await call('disk_usage', { group: '私有组' })).failed, true);
    const intersection = await call('disk_usage', { hosts: [testing[0], '生产-离线'], group: '测试组' });
    assert.deepEqual(intersection.data.results.map(({ host }) => host), [testing[0]]);
    const first = await call('disk_usage', { group: '测试组' });
    assert.equal(first.data.total, 13);
    assert.equal(first.data.next_offset, 12);
    assert.equal(first.data.results.length, 12);
    const continuation = { group: '测试组', offset: first.data.next_offset, snapshot: first.data.snapshot };
    const second = await call('disk_usage', continuation);
    assert.equal(second.data.next_offset, null);
    assert.deepEqual(second.data.results.map(({ host }) => host), [testing.at(-1)]);
    const missingSnapshot = await call('disk_usage', { group: '测试组', offset: 12 });
    assert.equal(missingSnapshot.data.reason, 'snapshot_required');
    db.setGroup('测试组', testing.slice(1));
    assert.equal((await call('disk_usage', continuation)).data.reason, 'scope_changed');
    assert.equal((await call('list_servers', { offset: 1, snapshot: list.snapshot })).data.reason, 'scope_changed');
    db.setGroup('测试组', testing);
    const responses = await Promise.all([
      call('disk_usage', { group: '测试组' }),
      call('disk_usage', { group: '测试组' }),
    ]);
    const activeCounts = responses.flatMap(({ data }) => data.results.map((result) => JSON.parse(result.stdout).active));
    assert.equal(Math.max(...activeCounts), 4);

    const mixed = await call('service_status', { hosts: ['生产-离线', testing[0]], service: 'api.service' });
    assert.equal(mixed.failed, false);
    assert.deepEqual(mixed.data.results.map(({ ok }) => ok), [false, true]);
    assert.deepEqual(JSON.parse(mixed.data.results[1].stdout).params, { service: 'api.service' });
    assert.doesNotMatch(JSON.stringify(mixed.data), /internal-connection-details/);
    const forbidden = await call('service_status', { service: 'unlisted.service', hosts: [testing[0]] });
    assert.equal(forbidden.failed, true);
    assert.equal(forbidden.data.results[0].reason, 'service_not_allowed');
    const logs = await call('service_logs', { service: 'api.service', lines: 200, group: '测试组' });
    assert.equal(logs.data.results.length, 12);
    assert.ok(logs.data.results.every((result) => result.truncated));
    assert.ok(logs.data.results.every((result) => result.stdout.includes('最新日志') && !result.stdout.includes('早期记录')));
    assert.doesNotMatch(JSON.stringify(logs.data), /a-test-secret|another-test-secret/);
    assert.ok(logs.data.results.reduce((n, r) => n + Buffer.byteLength(r.stdout), 0) <= 36 * 1024);

    const queued = testing.slice(0, 8);
    const hostWithWait = (name) => ({ name, hostname: 'original.example', services: ['wait.service'] });
    for (const name of queued) db.putHost(hostWithWait(name));
    db.setGroup('测试组', queued);
    db.addMembers('生产组', [queued[4]]);
    const inProgress = call('service_status', { group: '测试组', service: 'wait.service' });
    const deadline = Date.now() + 5000;
    while (!existsSync(join(project, 'started-' + queued[3])) && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    assert.ok(existsSync(join(project, 'started-' + queued[3])));
    db.setGroup('测试组', queued.filter((name) => name !== queued[4]));
    db.putHost({ ...hostWithWait(queued[5]), hostname: 'replacement.example' });
    db.putHost({ ...hostWithWait(queued[6]), services: [] });
    writeFileSync(join(project, 'release'), '');
    const completed = (await inProgress).data.results;
    assert.deepEqual(completed.filter((row) => !row.ok).map((row) => [row.host, row.reason]), [
      [queued[4], 'binding_changed'], [queued[5], 'binding_changed'], [queued[6], 'binding_changed'],
    ]);
    assert.ok(queued.slice(4, 7).every((name) => !existsSync(join(project, 'started-' + name))));

    const largeList = Array.from({ length: 101 }, (_, i) => '机-' + String(i).padStart(3, '0'));
    db.createHosts(largeList.map((name) => ({ name, hostname: 'test.example' })));
    db.setGroup('翻页组', largeList);
    db.bindProject(project, ['翻页组']);
    const firstList = (await call('list_servers')).data;
    assert.equal(firstList.next_offset, 100);
    const listPage = { offset: firstList.next_offset, snapshot: firstList.snapshot };
    assert.deepEqual((await call('list_servers', listPage)).data.servers.map((entry) => entry.name), largeList.slice(100));
    db.removeHost(largeList[0]);
    assert.equal((await call('list_servers', listPage)).data.reason, 'scope_changed');
    db.bindProject(project, ['测试组', '生产组']);

    db.setGroup('测试组', [testing[1]]);
    const updated = (await call('disk_usage', { group: '测试组' })).data;
    assert.deepEqual(updated.results.map(({ host }) => host), [testing[1]]);
    db.bindProject(project, []);
    assert.equal((await call('list_servers')).data.total, 0);
    assert.equal((await call('disk_usage')).failed, true);
  } finally {
    try {
      await client.close();
    } finally {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

test('all-hosts stdio works without project bindings and restricts every query to one explicit host', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-mcp-all-'));
  const home = join(dir, 'inventory');
  const cwd = join(dir, 'unbound project');
  mkdirSync(cwd);
  const db = openStore(home);
  const client = new Client({ name: 'independent-mcp-client', version: '1.0' });
  const cliClient = new Client({ name: 'independent-cli-client', version: '1.0' });
  const env = { RYSSH_HOME: home };
  try {
    db.putHost({ name: '开发机', hostname: 'private.example', username: 'privateuser',
      identityFile: '/private/id_ed25519', services: ['api.service'] });
    db.putHost({ name: '备用机', hostname: 'other.example', username: 'anotheruser', auth: 'password' });
    db.setGroup('开发', ['开发机']);
    db.setGroup('空组', []);

    const cli = fileURLToPath(new URL('../bin/ryssh.js', import.meta.url));
    const args = [cli, 'mcp', '--all-hosts'];
    assert.throws(() => execFileSync(process.execPath, [...args, '--project', cwd], { stdio: 'pipe' }), /只能选择一个/);
    await cliClient.connect(new StdioClientTransport({ command: process.execPath, args, cwd, env, stderr: 'pipe' }));
    const listing = await cliClient.callTool({ name: 'list_servers', arguments: {} });
    assert.equal(listing.isError, false);
    const listed = JSON.parse(listing.content[0].text);
    assert.deepEqual(listed.groups, ['开发', '空组']);
    assert.deepEqual(listed.servers, [
      { name: '备用机', services: [], groups: [] },
      { name: '开发机', services: ['api.service'], groups: ['开发'] },
    ]);
    assert.doesNotMatch(listing.content[0].text, /private|\.example|anotheruser|keychain|ed25519/);

    const mcp = new URL('../src/mcp.js', import.meta.url).href;
    await client.connect(new StdioClientTransport({ command: process.execPath, cwd, env, stderr: 'pipe',
      args: ['--input-type=module', '-e',
        'import { startMcp } from ' + JSON.stringify(mcp) + '; await startMcp({allHosts:true,query:' + fakeQuery.toString() + '})'],
    }));
    const call = (name, arguments_ = {}) => client.callTool({ name, arguments: arguments_ });
    const { tools } = await client.listTools();
    const disk = tools.find(tool => tool.name === 'disk_usage');
    assert.deepEqual(disk.inputSchema.required, ['host']);
    assert.deepEqual(Object.keys(disk.inputSchema.properties), ['host']);
    assert.match(client.getInstructions(), /按用户选定/);

    for (const arguments_ of [{}, { hosts: ['开发机', '备用机'] }, { group: '开发' }, { host: '未知机' },
      { host: '开发机', hosts: ['备用机'] }, { host: '开发机', command: 'whoami' }]) {
      assert.equal((await call('disk_usage', arguments_)).isError, true);
    }
    const report = await call('disk_usage', { host: '备用机' });
    const results = JSON.parse(report.content[0].text).results;
    assert.deepEqual(results.map(({ host, ok }) => [host, ok]), [['备用机', true]]);
    const service = await call('service_status', { host: '开发机', service: 'api.service' });
    assert.equal(service.isError, false);
    assert.deepEqual(JSON.parse(JSON.parse(service.content[0].text).results[0].stdout).params, { service: 'api.service' });
    assert.equal((await call('service_status', { host: '备用机', service: 'api.service' })).isError, true);
    db.removeHost('开发机');
    db.putHost({ name: '新机器', hostname: 'new.example' });
    assert.equal((await call('disk_usage', { host: '开发机' })).isError, true);
    assert.equal((await call('disk_usage', { host: '新机器' })).isError, false);
    const current = await cliClient.callTool({ name: 'list_servers', arguments: {} });
    assert.deepEqual(JSON.parse(current.content[0].text).servers.map(({ name }) => name), ['备用机', '新机器']);
  } finally {
    await Promise.allSettled([client.close(), cliClient.close()]);
    db.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('operational MCP tools execute commands and SFTP with host isolation and secret redaction', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-mcp-ops-'));
  const home = join(dir, 'inventory');
  const project = join(dir, 'proj');
  mkdirSync(project);
  const db = openStore(home);
  const client = new Client({ name: 'ryssh-ops-client', version: '1.0' });
  const env = { RYSSH_HOME: home };
  try {
    db.putHost({ name: '应用服', hostname: 'app.example', username: 'deploy' });
    db.putHost({ name: '未绑定服', hostname: 'other.example', username: 'deploy' });
    db.setGroup('生产', ['应用服']);
    db.bindProject(project, ['生产']);

    const fakeExec = async (host, command, options) => ({
      host: host.name, ok: true, code: 0, reason: null, truncated: false,
      stdout: JSON.stringify({ host: host.name, command, cwd: options.cwd, timeoutMs: options.timeoutMs }) + '\npassword=super-secret-val',
      stderr: '',
    });
    const fakeSftp = async (host, action, remotePath, localPath, options) => {
      if (action === 'list') return { path: remotePath, entries: [{ name: 'app.jar', kind: 'file', size: 123, mtime: 1 }] };
      return { bytes: 42, action, remotePath, localPath, overwrite: options.overwrite, replaceLocal: options.replaceLocal };
    };
    const mcp = new URL('../src/mcp.js', import.meta.url).href;
    await client.connect(new StdioClientTransport({
      command: process.execPath, cwd: project, env, stderr: 'pipe',
      args: ['--input-type=module', '-e',
        'import { startMcp } from ' + JSON.stringify(mcp) + '; await startMcp({exec:' + fakeExec.toString() + ',sftp:' + fakeSftp.toString() + '})'],
    }));
    const call = async (name, args) => {
      const res = await client.callTool({ name, arguments: args });
      return { failed: Boolean(res.isError), data: JSON.parse(res.content[0].text) };
    };

    const execOk = await call('run_command', { host: '应用服', command: 'systemctl restart app', cwd: '/opt/app', timeout: 120 });
    assert.equal(execOk.failed, false);
    assert.equal(execOk.data.ok, true);
    assert.match(execOk.data.stdout, /systemctl restart app/);
    assert.match(execOk.data.stdout, /\[已隐藏\]/);
    assert.doesNotMatch(execOk.data.stdout, /super-secret-val/);

    const execDenied = await call('run_command', { host: '未绑定服', command: 'whoami' });
    assert.equal(execDenied.failed, true);

    const listed = await call('sftp_list', { host: '应用服', remote_path: '/opt/app' });
    assert.equal(listed.failed, false);
    assert.equal(listed.data.entries[0].name, 'app.jar');

    const uploaded = await call('sftp_upload', {
      host: '应用服', local_path: '/tmp/app.jar', remote_path: '/opt/app/app.jar', overwrite: true,
    });
    assert.equal(uploaded.failed, false);
    assert.equal(uploaded.data.bytes, 42);

    const downloaded = await call('sftp_download', {
      host: '应用服', remote_path: '/opt/app/app.jar', local_path: '/tmp/out.jar', overwrite: true,
    });
    assert.equal(downloaded.failed, false);
    assert.equal(downloaded.data.bytes, 42);

    const sftpDenied = await call('sftp_upload', {
      host: '未绑定服', local_path: '/tmp/a', remote_path: '/tmp/b',
    });
    assert.equal(sftpDenied.failed, true);
  } finally {
    await client.close();
    db.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
