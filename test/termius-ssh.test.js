import assert from 'node:assert/strict';
import test from 'node:test';
import { parseTermiusSsh } from '../src/termius-ssh.js';

// Deliberately nonexistent. Parsing the provided text must never open the
// source, an IdentityFile, Include paths, or a user's Termius storage.
const file = '/missing/RySSH fixture/sshconfig';

test('Termius exporter syntax yields an exact file-backed alias, with an explicit optional group', () => {
  const config = [
    '# Group: this is an ordinary comment',
    'Host shop-prod',
    '    hostname shop.example.com',
    '    user deploy',
    '    port 2202',
    '    identityfile ~/.termius/ssh_keys/shop',
    'Host bastion',
    '    hostname 2001:db8::12',
    '    port 22',
  ].join('\r\n');
  const { records, warnings, skipped } = parseTermiusSsh(config, file, { group: '商城 生产' });
  assert.deepEqual(records.map((row) => row.login), ['deploy@shop.example.com:2202', '[2001:db8::12]:22']);
  assert.deepEqual(records[0].host, { name: 'shop-prod', alias: 'shop-prod', configFile: file, services: [] });
  assert.ok(records.every((row) => row.groups.join('') === '商城 生产'));
  assert.ok(warnings.some((line) => line.includes('移动')));
  assert.deepEqual(skipped, []);
  assert.deepEqual(parseTermiusSsh(config, file).records[0].groups, []);
});

test('unescaped Termius labels retain spaces and Unicode; an unquoted multiword key path is recovered', () => {
  const config = [
    'Host 生产 二号',
    '    hostname server.example.com',
    '    user ops',
    '    port 2022',
    '    identityfile ~/.termius/ssh_keys/Production Key',
    'Host api',
    '    hostname api.example.com',
  ].join('\n');
  const { records, warnings, skipped } = parseTermiusSsh(config, file);
  assert.deepEqual(skipped, []);
  assert.deepEqual(records[0].host, {
    name: '生产 二号', hostname: 'server.example.com', username: 'ops', port: 2022,
    services: [], identityFile: '~/.termius/ssh_keys/Production Key',
  });
  // The original file contains an invalid OpenSSH IdentityFile line.
  assert.equal(records[1].host.hostname, 'api.example.com');
  assert.ok(warnings.some((line) => line.includes('直连')));
});

test('label token collisions, duplicate names and defaults cannot redirect another target', () => {
  const { records, skipped } = parseTermiusSsh([
    'Host *', '  User deploy',
    'Host Web Primary', ' HostName first.example',
    'Host Web', ' HostName second.example',
    'Host Web', ' HostName extra.example',
    'Host local', '  HostName local.example', '  ProxyJump gateway',
    '  IdentityFile "/private/keys/a # quoted path"',
    'Host 销售', '  HostName sales.example', ' ProxyJump gateway',
  ].join('\n'), file);
  assert.deepEqual(records.map((row) => row.host.name), ['Web Primary', 'Web', 'local']);
  assert.equal(records[0].login, 'deploy@first.example:22');
  assert.equal(records[1].host.hostname, 'second.example');
  assert.equal(records[2].host.configFile, file);
  assert.ok(skipped.some((row) => row.name === '*' && row.reason.includes('通配')));
  assert.ok(skipped.some((row) => row.name === 'Web' && row.reason.includes('重复')));
  assert.ok(skipped.some((row) => row.name === '销售' && row.reason.includes('额外 SSH 选项')));
});

test('command-bearing or external config options reject the complete file without revealing arguments', () => {
  for (const directive of ['Match exec', 'ProxyCommand', 'LocalCommand', 'Include', 'KnownHostsCommand', 'PKCS11Provider']) {
    assert.throws(() => parseTermiusSsh('Host ok\n HostName a.example\n' + directive + ' PRIVATE-MARKER', file),
      (error) => error.message.includes('第 3 行') && !error.message.includes('PRIVATE-MARKER'));
  }
  assert.throws(() => parseTermiusSsh('Host "open', file), /引号/);
  assert.throws(() => parseTermiusSsh('Host example\n ProxyJump ${EXTERNAL_HOP}', file), /跳板/);
  assert.throws(() => parseTermiusSsh('Host a', 'relative'), /绝对路径/);
  const invalid = parseTermiusSsh('Host item\n HostName ok.example\n Port 0x16', file);
  assert.equal(invalid.records.length, 0);
  assert.equal(invalid.skipped[0].name, 'item');
});
