import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, rmSync, statSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { promisify } from 'node:util';
import { openStore } from '../src/store.js';

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'ryssh-store-'));
  const directory = join(root, 'store');
  const project = join(root, 'project');
  mkdirSync(project);
  const store = openStore(directory);
  t.after(() => {
    store.close();
    rmSync(root, { recursive: true, force: true });
  });
  return { directory, project, root, store };
}

test('项目动态获得所属分组的服务器，更新或删除后立即生效', t => {
  const { store, project, root } = fixture(t);
  const secondProject = join(root, 'second');
  mkdirSync(secondProject);
  store.putHost({ name: '开发一', alias: 'dev1' });
  store.putHost({ name: '开发二', hostname: 'dev2.example.org', username: 'ops', port: 2222 });
  store.setGroup('后台', ['开发一', '开发一', '开发二']);
  store.setGroup('预演', ['开发一']);
  assert.deepEqual(store.getBoundHosts(project), []);
  store.bindProject(project, ['后台', '预演', '后台']);
  store.bindProject(secondProject, ['预演']);
  assert.deepEqual(store.getBoundHosts(project).map(host => host.name), ['开发一', '开发二']);
  store.setGroup('后台', ['开发二']);
  store.putHost({ name: '开发二', hostname: '2001:db8::2', username: 'ops', auth: 'keychain' });
  assert.deepEqual(store.getBoundHosts(project)[1], {
    name: '开发二', hostname: '2001:db8::2', username: 'ops', auth: 'keychain', services: [],
  });
  store.removeHost('开发一');
  assert.deepEqual(store.listGroups(), [{ name: '后台', hosts: ['开发二'] }, { name: '预演', hosts: [] }]);
  assert.deepEqual(store.getBoundHosts(secondProject), []);
  store.removeGroup('后台');
  assert.deepEqual(store.getBinding(project), ['预演']);
  assert.deepEqual(store.getBoundHosts(project), []);
  store.bindProject(project, []);
  assert.deepEqual(store.getBinding(project), []);
});

test('写入失败完整回滚，非法 SSH 参数和秘密字段不会保存', t => {
  const { store, project } = fixture(t);
  store.putHost({ name: 'server', alias: 'dev', identityFile: '~/.ssh/id_ed25519', services: ['api.service'] });
  store.setGroup('g', ['server']);
  store.bindProject(project, ['g']);
  assert.throws(() => store.setGroup('g', ['stale']), /服务器不存在/);
  assert.throws(() => store.setGroup('new-group', ['stale']), /服务器不存在/);
  assert.throws(() => store.bindProject(project, ['missing']), /分组不存在/);
  assert.deepEqual(store.listGroups(), [{ name: 'g', hosts: ['server'] }]);
  assert.deepEqual(store.getBinding(project), ['g']);
  const invalidHosts = [
    { alias: '-p' }, { alias: 'all*' }, { alias: 'a\n' }, { alias: 'dev', password: 'secret' },
    { hostname: 'dev.example.org', username: 'x y' }, { hostname: 'dev', port: 0 },
    { alias: 'dev', hostname: 'localhost' }, { alias: 'dev', identityFile: 'relative/path' },
    { alias: 'dev', services: ['--help'] }, { alias: 'dev', auth: 'keychain' },
    { hostname: 'dev', auth: 'keychain' },
    { hostname: 'dev', username: 'ops', auth: 'keychain', identityFile: '/id' },
    { hostname: 'dev', auth: 'agent-only' }, { hostname: 'dev; exit' },
  ];
  for (const fields of invalidHosts) assert.throws(() => store.putHost({ name: 'server', ...fields }));
  assert.throws(() => store.setGroup('all*', []));
  assert.deepEqual(store.listHosts(), [{
    name: 'server', alias: 'dev', auth: 'key', identityFile: '~/.ssh/id_ed25519', services: ['api.service'],
  }]);
});

test('项目路径解析符号链接，第二个连接能读到数据，清单仅本人可读写', t => {
  const { store, project, root, directory } = fixture(t);
  const link = join(root, 'project-link');
  symlinkSync(project, link);
  store.setGroup('空组', []);
  store.bindProject(link, ['空组']);
  const another = openStore(directory);
  try {
    assert.deepEqual(another.getBinding(project), ['空组']);
    assert.deepEqual(another.getBoundHosts(link), []);
    assert.throws(() => another.bindProject('.', ['空组']), /绝对路径/);
    assert.throws(() => another.getBinding(join(root, 'missing')), /目录/);
  } finally {
    another.close();
  }
  assert.equal(statSync(directory).mode & 0o777, 0o700);
  const [database] = readdirSync(directory);
  assert.equal(statSync(join(directory, database)).mode & 0o777, 0o600);
});

test('多个进程通过 RYSSH_HOME 写同一清单时保留所有更新', async t => {
  const { store, directory } = fixture(t);
  const storeUrl = new URL('../src/store.js', import.meta.url).href;
  const source = `
    import { openStore } from ${JSON.stringify(storeUrl)};
    const db = openStore();
    const id = process.argv[1];
    db.createHosts([{ name: id, alias: id }]);
    db.addMembers('shared', [id]);
    db.close();
  `;
  const ids = ['a', 'b', 'c', 'd'];
  await Promise.all(ids.map(id => promisify(execFile)(process.execPath, ['--input-type=module', '-e', source, id], {
    env: { ...process.env, RYSSH_HOME: directory },
  })));
  assert.deepEqual(store.listGroups(), [{ name: 'shared', hosts: ids }]);
});

test('批量新增保留重名服务器，项目分组只返回绑定内容并保留空组', t => {
  const { store, project } = fixture(t);
  const host = { name: 'demo', alias: 'demo' };
  assert.equal(store.createHosts([host, host]), 1);
  assert.equal(store.createHosts([{ name: 'demo', alias: 'another' }]), 0);
  assert.equal(store.listHosts()[0].alias, 'demo');
  assert.throws(() => store.createHosts([{ name: 'before', alias: 'before' }, { name: '*', alias: 'bad' }]));
  assert.equal(store.listHosts().length, 1);
  store.addMembers('empty', []);
  store.setGroup('hidden', ['demo']);
  store.addMembers('g', ['demo']);
  store.bindProject(project, ['g', 'empty']);
  assert.deepEqual(store.getBoundGroups(project), [{ name: 'empty', hosts: [] }, { name: 'g', hosts: ['demo'] }]);
});

test('拒绝不私有的数据目录并保留原有权限', t => {
  const { root } = fixture(t);
  const shared = join(root, 'shared');
  mkdirSync(shared);
  chmodSync(shared, 0o755);
  assert.throws(() => openStore(shared), /专用目录/);
  assert.equal(statSync(shared).mode & 0o777, 0o755);
});

test('向导的录入、加组和项目绑定一起提交，失败后可重试', t => {
  const { store, project } = fixture(t);
  const direct = { name: '预演', hostname: 'stage.example.test', username: 'ops' };
  assert.throws(() => store.setupProject(project, '组', ['不存在'], [direct]));
  assert.deepEqual(store.listHosts(), []);
  assert.deepEqual(store.listGroups(), []);
  store.setupProject(project, '组', ['预演'], [direct]);
  assert.deepEqual(store.getBoundHosts(project).map(host => host.name), ['预演']);
  assert.throws(() => store.setupProject(project, '其他组', ['预演'], [{ name: '预演', alias:'other' }]));
  assert.deepEqual(store.getBinding(project), ['组']);
});

test('editing a group name carries bindings and rolls back conflicts or invalid membership', t => {
  const { store, project } = fixture(t);
  store.putHost({ name: '测试机', hostname: 'test.example.invalid', username: 'ops' });
  store.setGroup('旧名', ['测试机']);
  store.setGroup('别组', []);
  store.bindProject(project, ['旧名', '别组']);
  assert.throws(() => store.renameGroup('旧名', '别组'), /同名/);
  assert.throws(() => store.renameGroup('旧名', '新名', ['不存在']), /服务器不存在/);
  assert.equal(store.getBoundHosts(project)[0].name, '测试机');
  assert.ok(store.getBinding(project).includes('旧名'));
  store.renameGroup('旧名', '新名');
  assert.deepEqual(store.listGroups().find(group => group.name === '新名').hosts, ['测试机']);
  assert.deepEqual(store.getBinding(project).sort(), ['别组', '新名']);
  store.renameGroup('新名', '空组', []);
  assert.ok(store.getBinding(project).includes('空组'));
  assert.deepEqual(store.getBoundHosts(project), []);
});
