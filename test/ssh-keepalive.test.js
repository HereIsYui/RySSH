import assert from 'node:assert/strict';
import childProcess, { execFileSync } from 'node:child_process';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { syncBuiltinESMExports } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { sshArguments } from '../src/ssh.js';
import { connectTerminal } from '../src/terminal.js';

test('terminal enables OpenSSH keepalives and preserves the effective alias interval and probe count', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ryssh-keepalive-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const configFile = join(dir, 'ssh_config');
  await writeFile(configFile, [
    'Host custom', '  ServerAliveInterval 77',
    'Host disabled', '  ServerAliveInterval 0', '  ServerAliveCountMax 0',
    'Host *', '  HostName 127.0.0.1', '  ServerAliveCountMax 8',
  ].join('\n'));

  // Exercise the normal terminal entry point, replacing only the final
  // interactive launch with OpenSSH's offline effective-configuration dump.
  for (const stream of [process.stdin, process.stdout]) {
    const original = Object.getOwnPropertyDescriptor(stream, 'isTTY');
    Object.defineProperty(stream, 'isTTY', { value: true, configurable: true });
    t.after(() => {
      if (original) Object.defineProperty(stream, 'isTTY', original);
      else delete stream.isTTY;
    });
  }
  const token = process.env.RYSSH_PROMPT_TOKEN;
  delete process.env.RYSSH_PROMPT_TOKEN;
  t.after(() => { if (token !== undefined) process.env.RYSSH_PROMPT_TOKEN = token; });
  const configs = [];
  const mock = t.mock.method(childProcess, 'spawnSync', (ssh, args) => {
    assert.equal(ssh, '/usr/bin/ssh');
    configs.push(execFileSync(ssh, ['-G', ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }));
    return { status: 0 };
  });
  syncBuiltinESMExports();
  t.after(() => { mock.mock.restore(); syncBuiltinESMExports(); });

  for (const [host, interval, count] of [
    [{ hostname: '127.0.0.1' }, 30, 3],
    [{ alias: 'default', configFile }, 30, 8],
    [{ alias: 'custom', configFile }, 77, 8],
    [{ alias: 'disabled', configFile }, 0, 0],
  ]) {
    await connectTerminal(host, false);
    assert.equal(configs.length, 1);
    const effective = configs.pop();
    assert.match(effective, new RegExp('^serveraliveinterval ' + interval + '$', 'm'));
    assert.match(effective, new RegExp('^serveralivecountmax ' + count + '$', 'm'));
  }
});

test('short MCP queries and reviewed AI commands keep their existing SSH options', () => {
  const host = { hostname: '127.0.0.1' };
  for (const args of [sshArguments(host, 'df -hP'), sshArguments(host, 'sh -s', false, true)]) {
    assert.ok(args.includes('ConnectTimeout=7'));
    assert.ok(!args.some(arg => /^ServerAlive/i.test(arg)));
  }
});
