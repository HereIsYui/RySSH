import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { openStore } from '../src/store.js';
import { termiusInventory } from '../src/termius.js';

function fixture(t, input) {
  const root = mkdtempSync(join(tmpdir(), 'ryssh-migration-'));
  const file = join(root, '来源.csv');
  writeFileSync(file, input);
  const db = openStore(join(root, 'inventory'));
  t.after(() => {
    db.close();
    rmSync(root, { recursive: true, force: true });
  });
  const preview = (options = {}) => termiusInventory(db, 'preview', { file, ...options });
  const commit = (report, options = {}) => termiusInventory(db, 'import', { file, snapshot: report.snapshot, ...options });
  return { db, file, root, preview, commit };
}

test('preview keeps the inventory intact; commit combines repeated rows and preserves hierarchical and local groups', (t) => {
  const { db, preview, commit } = fixture(t, [
    'Label,Address,Username,Group',
    '商城,api.example,deploy,华东/生产',
    '商城,api.example,deploy,值班',
    '日志,logs.example,,',
  ].join('\n'));
  db.putHost({ name: '已有主机', hostname: 'existing.example' });
  db.setGroup('华东/生产', ['已有主机']);
  const options = { group: '导入/未分类' };
  const first = preview(options);
  assert.deepEqual(first.hosts.map((host) => host.status), ['new', 'new']);
  assert.ok(first.hosts.every((host) => host.auth === 'unspecified'));
  assert.deepEqual(first.groups.sort(), ['华东/生产', '导入/未分类', '值班'].sort());
  assert.deepEqual(db.listHosts().map((host) => host.name), ['已有主机']);
  commit(first, options);
  const expected = db.listGroups();
  assert.deepEqual(expected.find((group) => group.name === '华东/生产').hosts.sort(), ['已有主机', '商城'].sort());
  assert.deepEqual(expected.find((group) => group.name === '导入/未分类').hosts, ['日志']);
  db.updateHost('商城', { services: ['api.service'] });
  const again = preview(options);
  assert.ok(again.hosts.every((host) => host.status === 'existing'));
  commit(again, options);
  assert.deepEqual(db.listGroups(), expected);
  assert.deepEqual(db.listHosts().find((host) => host.name === '商城').services, ['api.service']);
});

test('source, local membership and project exposure changes invalidate outstanding previews before any write', (t) => {
  const { db, file, root, preview, commit } = fixture(t, 'Label,Address,Group\n新机,one.example,研发/测试');
  db.putHost({ name: '哨兵', hostname: 'keep.example' });
  db.setGroup('研发/测试', []);
  const oldFile = preview();
  writeFileSync(file, 'Label,Address,Group\n新机,two.example,研发/测试');
  assert.throws(() => commit(oldFile), /重新预览/);
  const oldMembers = preview();
  db.addMembers('研发/测试', ['哨兵']);
  assert.throws(() => commit(oldMembers), /重新预览/);
  const oldExposure = preview();
  const project = join(root, 'project');
  mkdirSync(project);
  db.bindProject(project, ['研发/测试']);
  assert.throws(() => commit(oldExposure), /重新预览/);
  assert.equal(db.listHosts().length, 1);
  const approved = preview();
  assert.ok(approved.warnings.some((text) => text.includes('已绑定 1 个项目')));
  commit(approved);
  assert.equal(db.getBoundHosts(project).find((host) => host.name === '新机').hostname, 'two.example');
});

test('same-name conflicts protect both existing destinations and ambiguous rows inside one source', (t) => {
  const { db, preview, commit } = fixture(t, [
    'Name,Hostname,Username,Group',
    '已存在,replacement.test,admin,外部',
    '重名,first.test,ops,导入一组',
    '重名,second.test,ops,导入二组',
    '可用,new.test,ops,应用',
  ].join('\n'));
  db.putHost({ name: '已存在', hostname: 'original.test', username: 'reader', services: ['original.service'] });
  const result = preview();
  assert.deepEqual(result.hosts.map((host) => host.status), ['conflict', 'conflict', 'new']);
  assert.deepEqual(result.groups, ['应用']);
  commit(result);
  const original = db.listHosts().find((host) => host.name === '已存在');
  assert.equal(original.hostname, 'original.test');
  assert.equal(original.username, 'reader');
  assert.deepEqual(original.services, ['original.service']);
  assert.ok(!db.listHosts().some((host) => host.name === '重名'));
  assert.deepEqual(db.listGroups(), [{ name: '应用', hosts: ['可用'] }]);
});

test('a repeat migration can add a reviewed key mapping, then keep it when the next import omits the mapping', (t) => {
  const { db, root, preview, commit } = fixture(t, 'Label,Address,Username,KeyLabel\n应用,app.example,ops,日常密钥');
  const path = join(root, 'fixture key');
  writeFileSync(path, 'public test placeholder');
  const options = { 'identity-map': [JSON.stringify(['日常密钥', path])] };
  let report = preview();
  assert.deepEqual(report.keyLabels, ['日常密钥']);
  assert.throws(() => commit(report, options), /重新预览/);
  commit(report);
  db.updateHost('应用', { services: ['api.service'] });
  assert.equal(db.listHosts()[0].keyLabel, '日常密钥');
  assert.equal(db.listHosts()[0].identityFile, undefined);
  report = preview(options);
  assert.equal(report.hosts[0].status, 'existing');
  assert.deepEqual(commit(report, options).usedIdentityFiles, [path]);
  assert.equal(db.listHosts()[0].identityFile, path);
  report = preview();
  assert.equal(report.hosts[0].status, 'existing');
  assert.deepEqual(commit(report).usedIdentityFiles, []);
  assert.equal(db.listHosts()[0].identityFile, path);
  assert.deepEqual(db.listHosts()[0].services, ['api.service']);
});

test('only selected identities used by accepted hosts are retained after a Termius import', (t) => {
  const { db, root, file, preview, commit } = fixture(t, '');
  const used = join(root, 'selected');
  const unused = join(root, 'conflict');
  const fromCsv = join(root, 'existing-file');
  for (const path of [used, unused, fromCsv]) writeFileSync(path, 'fixture');
  writeFileSync(file, [
    'Label,Address,KeyLabel,IdentityFile',
    '应用,app.example,部署,',
    '备机,backup.example,部署,',
    '重名,other.example,旧机,',
    '手选,local.example,本机,' + fromCsv,
  ].join('\n'));
  db.putHost({ name: '重名', hostname: 'original.example' });
  const mappings = { 'identity-map': [JSON.stringify(['部署', used]), JSON.stringify(['旧机', unused])] };
  const report = preview(mappings);
  assert.deepEqual(report.usedIdentityFiles, [used]);
  assert.deepEqual(commit(report, mappings).usedIdentityFiles, [used]);
  assert.deepEqual(db.listHosts().filter(h => h.identityFile === used).map(h => h.name).sort(), ['应用', '备机'].sort());
  assert.equal(db.listHosts().find(h => h.name === '手选').identityFile, fromCsv);
  assert.equal(db.listHosts().some(h => h.identityFile === unused), false);

  // The same path can come from CSV or from a newly staged local mapping.
  // Changing its provenance must invalidate the preview used for cleanup.
  const withCsvPathMapped = { 'identity-map': [...mappings['identity-map'], JSON.stringify(['本机', fromCsv])] };
  assert.throws(() => commit(preview(mappings), withCsvPathMapped), /重新预览/);

  writeFileSync(file, 'Label,Address,KeyLabel\n重名,other.example,旧机');
  assert.deepEqual(commit(preview(mappings), mappings).usedIdentityFiles, []);
});
