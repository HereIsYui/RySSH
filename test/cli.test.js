import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { parse } from 'smol-toml';
import { cliFile } from '../src/config.js';
import { passwordAccount, passwordEnvironment } from '../src/ssh-passwords.js';

function fixture(t, extraEnv = {}) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'ryssh-cli-')));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const project = join(root, '我的 项目');
  const directory = join(project, '.codex');
  mkdirSync(directory, { recursive: true });
  const config = join(directory, 'config.toml');
  const env = { ...process.env, ...extraEnv, RYSSH_HOME: join(root, '清单') };
  const run = (...args) => spawnSync(process.execPath, [cliFile, ...args], { encoding: 'utf8', env, cwd: project });
  const ok = (...args) => {
    const result = run(...args);
    assert.equal(result.status, 0, result.stderr);
    return result.stdout;
  };
  return { project, root, config, run, ok };
}

test('真实 CLI 导入、按组绑定、更新、移出和解绑。重复安装保留既有配置', t => {
  const { project, root, config, ok } = fixture(t);
  const sshConfig = join(root, 'my ssh config');
  writeFileSync(sshConfig, 'Host "web1" web2\n  User worker\nHost * !bad\nHost web1\n');
  const original = '# keep my comments\n[mcp_servers.other]\ncommand="other"\n';
  writeFileSync(config, original);
  assert.match(ok('host','import','--file',sshConfig,'--service','demo.service'), /新增 2/);
  assert.match(ok('host','import','--file',sshConfig), /新增 0/);
  const hosts = JSON.parse(ok('host','list'));
  assert.deepEqual(hosts.map(host => host.name), ['web1','web2']);
  assert.equal(hosts[0].configFile, sshConfig);
  ok('group','add','测试','web1','web2');
  ok('project','bind','测试');
  const installed = readFileSync(config, 'utf8');
  assert.ok(installed.startsWith(original));
  const ryssh = parse(installed).mcp_servers.ryssh;
  assert.equal(ryssh.cwd, project);
  assert.deepEqual(ryssh.args, [cliFile,'mcp']);
  assert.equal(ryssh.env.RYSSH_HOME, join(root, '清单'));
  assert.deepEqual(ryssh.env_vars, ['SSH_AUTH_SOCK']);
  ok('project','install');
  assert.equal(readFileSync(config, 'utf8'), installed);
  ok('host','update','web1','--hostname','app.example.test','--user','ops');
  ok('host','services','web1','api.service');
  const changed = JSON.parse(ok('host','list'))[0];
  assert.equal(changed.alias, undefined);
  assert.equal(changed.configFile, undefined);
  assert.equal(changed.hostname, 'app.example.test');
  assert.deepEqual(changed.services, ['api.service']);
  assert.deepEqual(JSON.parse(ok('project','show')).servers, ['web1','web2']);
  ok('group','drop','测试','web1');
  assert.deepEqual(JSON.parse(ok('project','show')).servers, ['web2']);
  ok('project','unbind');
  assert.deepEqual(JSON.parse(ok('project','show')).servers, []);
});

test('配置冲突、损坏配置或未建立的分组都保留原来的绑定和配置', t => {
  const { config, ok, run } = fixture(t);
  ok('group','set','原组');
  ok('group','set','新组');
  ok('project','bind','原组');
  for (const contents of ['[mcp_servers.ryssh]\ncommand="another"\n', 'malformed = [']) {
    writeFileSync(config, contents);
    assert.equal(run('project','bind','新组').status, 1);
    assert.equal(readFileSync(config, 'utf8'), contents);
    assert.deepEqual(JSON.parse(ok('project','show')).groups, ['原组']);
  }
  assert.equal(run('project','bind','无此组').status, 1);
});

test('钥匙串按登录目标取密码，askpass 拒绝指纹确认或私钥口令提示', t => {
  const base = { auth: 'keychain', username: 'ops', hostname: 'app.example.test' };
  assert.equal(passwordAccount(base), passwordAccount({ ...base, hostname: 'APP.EXAMPLE.TEST', port: 22 }));
  assert.notEqual(passwordAccount(base), passwordAccount({ ...base, port: 2222 }));
  assert.notEqual(passwordAccount(base), passwordAccount({ ...base, username: 'other' }));
  if (process.platform !== 'darwin') return;
  const env = passwordEnvironment(base);
  for (const prompt of ['Enter passphrase for key:', 'Confirm new host?', 'unrecognized']) {
    const result = spawnSync(env.SSH_ASKPASS, [prompt], { env, encoding:'utf8' });
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
  }
});

test('SSH 标签重连前核对目标，普通命令行连接仍按名称取当前主机', t => {
  const token = 'a'.repeat(32);
  const { ok, run } = fixture(t, { RYSSH_CONNECTION_TOKEN: token });
  ok('host', 'add', '演练机', '--hostname', 'app.example.test', '--user', 'ops', '--port', '2222');
  const [target] = JSON.parse(ok('host', 'list'));
  const connect = (...args) => run('host', 'connect', target.name, '--verify', '--chinese-queries', ...args);
  const pinned = host => connect('--expected', JSON.stringify(host));
  // Pipes are deliberately not TTYs. Accepted targets stop before starting OpenSSH.
  assert.match(connect().stderr, /交互终端/);
  assert.match(pinned({ ...target, services: ['other.service'] }).stderr, /交互终端/);
  for (const field of ['name', 'alias', 'configFile', 'auth', 'username', 'port', 'identityFile', 'hostname']) {
    const changed = pinned({ ...target, [field]: field === 'port' ? 22 : 'changed' });
    assert.equal(changed.status, 1);
    assert.match(changed.stderr, /连接资料已更改/);
    assert.equal(changed.stdout, `\x1b]782;ryssh-${token}:target_changed\x07`);
  }
  assert.match(connect('--expected', '{bad').stderr, /有效的会话主机资料/);
  assert.match(connect('--expected', '').stderr, /有效的会话主机资料/);

  // The tab receives the updated auth tag when the first password is saved.
  ok('host', 'update', target.name, '--auth', 'password');
  const saved = { ...target, auth: 'keychain' };
  assert.match(pinned(saved).stderr, /交互终端/);
  ok('host', 'update', target.name, '--user', 'someone');
  assert.match(pinned(saved).stderr, /连接资料已更改/);
  ok('host', 'update', target.name, '--user', 'ops', '--hostname', 'another.example.test');
  assert.match(pinned(saved).stderr, /连接资料已更改/);
  assert.match(connect().stderr, /交互终端/);
  ok('host', 'remove', target.name);
  assert.match(pinned(saved).stdout, /:target_changed/);
});

test('SFTP 标签复用 SSH 的目标校验，资料变化时只通过错误通道提示', t => {
  const { ok, run } = fixture(t, { RYSSH_CONNECTION_TOKEN: 'b'.repeat(32) });
  ok('host', 'add', '文件机', '--hostname', 'files.example.test', '--user', 'ops', '--auth', 'password');
  const [target] = JSON.parse(ok('host', 'list'));
  const session = (...args) => run('sftp', 'session', target.name, ...args);
  const pinned = () => session('--expected', JSON.stringify(target));
  // EOF without a request closes accepted sessions before any network operation.
  assert.equal(pinned().status, 0);
  assert.match(session('--expected', '{bad').stderr, /有效的会话主机资料/);
  ok('host', 'update', target.name, '--hostname', 'replacement.example.test');
  const changed = pinned();
  assert.equal(changed.status, 1);
  assert.equal(changed.stdout, '');
  assert.match(changed.stderr, /连接资料已更改，请从服务器列表重新打开/);
  assert.doesNotMatch(changed.stderr, /example\.test/);
  assert.equal(session().status, 0);
  ok('host', 'remove', target.name);
  assert.match(pinned().stderr, /清单中找不到主机/);
});

test('图形表单完整更新时清空已移除的字段，阻止重复新建覆盖分组', t => {
  const { ok, run, root } = fixture(t);
  const cfg = join(root, 'server-config');
  writeFileSync(cfg, 'Host demo\n  HostName old.example.test\n');
  ok('host','add','主机','--alias','demo','--config-file',cfg,'--port','2222','--identity','/tmp/id','--service','old.service');
  ok('group','set','--new','分组','主机');
  assert.equal(run('group','set','--new','分组').status, 1);
  ok('host','update','主机','--replace','--hostname','new.example.test','--user','ops','--auth','keychain');
  assert.deepEqual(JSON.parse(ok('host','list')), [{ name:'主机', hostname:'new.example.test', username:'ops', auth:'keychain', services:[] }]);
  assert.deepEqual(JSON.parse(ok('group','list')), [{name:'分组', hosts:['主机']}]);
  assert.equal(run('host','update','主机','--replace','--hostname','bad host').status, 1);
  assert.equal(JSON.parse(ok('host','list'))[0].hostname, 'new.example.test');
});

test('批量匹配只为同标签未配置的主机选文件，错误时整批回滚，重试可复用', t => {
  const { root, ok, run } = fixture(t);
  const file = join(root, '来源.csv');
  writeFileSync(file, ['Label,Address,KeyLabel', '甲,a.test,生产', '乙,b.test,生产', '丙,c.test,备份', '丁,d.test,生产'].join('\n'));
  const plan = JSON.parse(ok('termius','preview','--file',file));
  ok('termius','import','--file',file,'--snapshot',plan.snapshot);
  const production = join(root,'旧 密钥'), backup = join(root,'备用'), missing = join(root,'未选择');
  for (const path of [production,backup]) writeFileSync(path, '测试路径占位', {mode:0o600});
  ok('host','update','丁','--identity',backup);
  const m = (label, path) => JSON.stringify([label, path]);
  assert.equal(run('host','map-keys','--mapping',m('生产',production),'--mapping',m('备份',missing)).status, 1);
  assert.equal(run('host','map-keys','--mapping',m('生产',production),'--mapping',m('生产',backup)).status, 1);
  assert.equal(JSON.parse(ok('host','list')).filter(h=>h.identityFile).length, 1);
  const apply = () => JSON.parse(ok('host','map-keys','--mapping',m('生产',production),'--mapping',m('备份',backup)));
  assert.deepEqual(apply(), { updated:3, labels:2 });
  assert.deepEqual(apply(), { updated:0, labels:0 });
  const files = Object.fromEntries(JSON.parse(ok('host','list')).map(h=>[h.name,h.identityFile]));
  assert.deepEqual(files, { '甲':production, '乙':production, '丙':backup, '丁':backup });
});

test('图形界面批量保存前核对目标，兼容两种 Unicode 密钥标签写法', t => {
  const { root, ok, run } = fixture(t);
  const file = join(root, '来源.csv');
  const label = 'café', decomposed = label.normalize('NFD');
  writeFileSync(file, 'Label,Address,Username,KeyLabel\n初始,one.test,ops,' + label + '\n新增,two.test,ops,' + decomposed + '\n');
  const plan = JSON.parse(ok('termius','preview','--file',file));
  ok('termius','import','--file',file,'--snapshot',plan.snapshot);
  const path = join(root, '仅作占位');
  writeFileSync(path, '路径测试', {mode:0o600});
  const mapping = JSON.stringify([decomposed, path]);
  const original = [label, '初始', 'one.test', 'ops', 22];
  const added = [label, '新增', 'two.test', 'ops', 22];
  const apply = targets => run('host','map-keys','--mapping',mapping,'--targets',JSON.stringify(targets));
  assert.match(apply([original]).stderr, /主机已变化/);
  assert.equal(JSON.parse(ok('host','list')).filter(h=>h.identityFile).length, 0);
  assert.equal(run('host','map-keys','--mapping',JSON.stringify([label,path]),'--mapping',mapping).status, 1);
  assert.deepEqual(JSON.parse(apply([added, original]).stdout), { updated:2, labels:1 });
});
