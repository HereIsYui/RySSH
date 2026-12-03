import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

test('desktop SFTP connection streams progress, cancels, retries and releases its helper', {
  skip: process.platform !== 'darwin' || !existsSync('/usr/libexec/sftp-server'),
}, t => {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-sftp-desktop-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const root = fileURLToPath(new URL('..', import.meta.url));
  const fixture = join(directory, 'fixture');
  const pinnedSDK = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(pinnedSDK) ? pinnedSDK : execFileSync('xcrun', ['--show-sdk-path'], { encoding: 'utf8' }).trim();
  execFileSync('swiftc', ['-sdk', sdk, '-o', fixture, 'desktop/SFTPConnection.swift', 'test/fixtures/sftp-connection.swift'], { cwd: root });

  const cli = join(root, 'bin/ryssh.js');
  const remote = join(directory, 'remote');
  mkdirSync(remote);
  const env = { ...process.env, RYSSH_HOME: join(directory, 'inventory'), RYSSH_TEST_REMOTE: remote };
  execFileSync(process.execPath, [cli, 'host', 'add', 'fixture', '--hostname', 'test.invalid', '--user', 'test'], { env });
  const hook = join(directory, 'subsystem.mjs');
  writeFileSync(hook, `
    import childProcess from 'node:child_process';
    import { Transform } from 'node:stream';
    const spawn = childProcess.spawn;
    childProcess.spawn = (file, args, options) => {
      if (file !== '/usr/bin/ssh') throw new Error('Unexpected child process');
      const server = spawn('/usr/libexec/sftp-server', ['-d', process.env.RYSSH_TEST_REMOTE], options);
      server.stdout = server.stdout.pipe(new Transform({
        transform(chunk, encoding, callback) { setTimeout(callback, 5, null, chunk); }
      }));
      return server;
    }
  `);
  const output = execFileSync(fixture, [process.execPath, hook, cli, directory], { env, timeout: 20_000 });
  assert.equal(output.length, 0);
});
