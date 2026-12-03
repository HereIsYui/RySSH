import assert from 'node:assert/strict';
import test from 'node:test';
import { parseTermiusCsv } from '../src/termius-csv.js';

const quote = (value) => '"' + value.replaceAll('"', '""') + '"';
const csv = (rows) => '\uFEFF' + rows.map((row) => row.map(quote).join(',')).join('\r\n') + '\r\n';

test('quoted window-capture CSV retains group paths and maps one key label across hosts', () => {
  const header = ['Label', 'Address', 'Port', 'Username', 'Group', 'KeyLabel', 'Auth', 'Note'];
  const key = '北京, "签名"';
  const input = csv([
    header, ['应用, "蓝"', 'alpha.example', '2222', 'ops', '公司 / 北京', key, 'key', '第一行\r\n第二行'],
    ['备份', '[2001:db8::1]', '', '', '', key, '', ''], header,
  ]);
  const unmapped = parseTermiusCsv(input, { group: '导入/其他' });
  assert.equal(unmapped.records.length, 2);
  assert.equal(unmapped.records[0].login, 'ops@alpha.example:2222');
  assert.equal(unmapped.records[1].login, '[2001:db8::1]:22');
  assert.deepEqual(unmapped.records.map((r) => r.groups), [['公司/北京'], ['导入/其他']]);
  assert.ok(unmapped.records.every((r) => r.keyLabel === key && r.host.auth === 'key' && !r.host.identityFile));
  assert.equal(unmapped.skipped.length, 1);
  assert.match(unmapped.skipped[0].reason, /重复表头/);
  const mapped = parseTermiusCsv(input, { identities: new Map([[key, '/nonexistent-fixture/key file']]) });
  assert.ok(mapped.records.every((record) => record.host.identityFile === '/nonexistent-fixture/key file'));
});

test('only password presence can select password authentication, and raw passwords, key text and passphrases never leave the parser', () => {
  const secrets = ['PRIVATE-PASS-CANARY', 'PRIVATE-BODY-CANARY', 'PRIVATE-PHRASE-CANARY'];
  const body = '-----BEGIN OPENSSH PRIVATE KEY-----\r\n' + secrets[1] + '\r\n-----END OPENSSH PRIVATE KEY-----';
  const input = csv([
    ['Name', 'IP Address', 'User', 'Password', 'Private Key', 'Passphrase', 'Auth'],
    ['数据库', 'db.example', 'reader', secrets[0], '', '', ''],
    ['文件机', 'files.example', 'ops', '', body, secrets[2], 'ssh key'],
    ['缺用户', 'empty.example', '', secrets[0], '', '', 'password'],
  ]);
  const actual = parseTermiusCsv(input);
  assert.deepEqual(actual.records.map((r) => r.host.auth), ['keychain', 'key']);
  assert.match(actual.skipped[0].reason, /用户名/);
  assert.match(actual.warnings.join(' '), /在 RySSH 中重新录入/);
  assert.match(actual.warnings.join(' '), /私钥正文/);
  const result = JSON.stringify(actual);
  assert.ok(secrets.every((secret) => !result.includes(secret)));
  assert.ok(!result.includes('BEGIN OPENSSH PRIVATE KEY'));
  for (const column of ['KeyLabel', 'IdentityFile', 'Label', 'Group']) {
    const values = column === 'Label'
      ? [['Address', column], ['safe.example', body]]
      : [['Label', 'Address', column], ['ok', 'safe.example', body]];
    const unsafe = parseTermiusCsv(csv(values));
    assert.equal(unsafe.records.length, 0);
    assert.ok(!JSON.stringify(unsafe).includes(secrets[1]));
  }
  assert.throws(() => parseTermiusCsv('Address,Password\nexample,"PRIVATE-PASS-CANARY'),
    (error) => error.message.includes('CSV') && !error.message.includes(secrets[0]));
});

test('CSV rejects ambiguous headers and skips malformed, routed and non-SSH rows', () => {
  assert.throws(() => parseTermiusCsv('Label,Name,Address\nx,y,server'), /重复/);
  assert.throws(() => parseTermiusCsv('Label,Port\na,22'), /地址列/);
  assert.throws(() => parseTermiusCsv('Label,Address\na,one\nAddress,Label\ntwo,b'), /表头/);
  const input = csv([
    ['名称', '服务器地址', '端口', '协议', 'Host Chain', '代理', '私钥路径'],
    ['业务机', 'example.test', '22', 'SSH', '', 'Direct', '~/my keys/ops'],
    ['路由', 'private.example', '22', 'SSH', 'bastion', '', ''],
    ['管理', 'rdp.example', '3389', 'RDP', '', '', ''],
    ['错端口', 'example.test', '2.2', '', '', '', ''],
    ['列数错', 'wrong', 'PRIVATE-MISPLACED-CANARY'],
  ]);
  const result = parseTermiusCsv(input);
  assert.equal(result.records.length, 1);
  assert.equal(result.records[0].host.identityFile, '~/my keys/ops');
  assert.equal(result.skipped.length, 4);
  assert.ok(!JSON.stringify(result).includes('PRIVATE-MISPLACED-CANARY'));
});

test('ordinary DNS labels can resemble column names without changing the column mapping', () => {
  const { records } = parseTermiusCsv('Label,Address,Username\nmy server,host,user');
  assert.equal(records[0].host.hostname, 'host');
  assert.deepEqual(records[0].groups, []);
  const mapped = parseTermiusCsv('HostName,SSH Port,Key Name\nexample.test,2222,prod', {
    identities: new Map([['prod', '-----BEGIN PRIVATE KEY-----DO-NOT-ECHO-----END PRIVATE KEY-----']]),
  });
  assert.equal(mapped.records.length, 0);
  assert.ok(!JSON.stringify(mapped).includes('DO-NOT-ECHO'));
});

test('only empty source authentication is called unspecified in the preview', () => {
  const { records, warnings } = parseTermiusCsv(csv([
    ['Label', 'Address', 'Username', 'Auth', 'KeyLabel', 'IdentityFile', 'Password', 'Passphrase', 'PrivateKey'],
    ['空', 'empty.test', 'ops', '', '', '', '', '', ''],
    ['已选默认', 'agent.test', '', 'auto', '', '', '', '', ''],
    ['标签', 'label.test', '', '', 'key-A', '', '', '', ''],
    ['路径', 'path.test', '', '', '', '~/keys/client', '', '', ''],
    ['密码', 'password.test', 'ops', '', '', '', 'fixture-password', '', ''],
    ['口令', 'phrase.test', '', '', '', '', '', 'fixture-phrase', ''],
    ['密钥', 'key.test', '', '', '', '', '', '', 'fixture-key'],
  ]));
  assert.deepEqual(records.filter((record) => record.previewAuth).map((record) => record.host.name), ['空']);
  assert.equal(records[0].previewAuth, 'unspecified');
  assert.equal(records[0].host.auth, 'key');
  assert.ok(!('previewAuth' in records[0].host));
  assert.ok(warnings.some((warning) => warning.includes('如使用密码，请在主机详情切换「账号密码」并录入')));
});
