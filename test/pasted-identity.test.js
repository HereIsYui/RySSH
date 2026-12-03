import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

test('pasted private files validate native and encrypted formats, preserve permissions and clean up only their own file', {
  skip: process.platform !== 'darwin',
}, t => {
  const folder = mkdtempSync(join(tmpdir(), 'ryssh-test-paste-'));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const askpass = join(folder, 'fixture-askpass');
  writeFileSync(askpass, '#!/bin/sh\nprintf "%s\\n" fixture-only-passphrase\n', { mode: 0o700 });
  const env = { HOME:folder, LC_ALL:'C', DISPLAY:'fixture', SSH_ASKPASS_REQUIRE:'force', SSH_ASKPASS:askpass };
  for (const [name, type, format, encrypted, cipher] of [
    ['plain','ed25519'], ['protected','ed25519',null,true], ['pem','ecdsa','PEM'],
    ['protected-pem','rsa','PEM',true], ['pkcs8','rsa','PKCS8'], ['protected-pkcs8','rsa','PKCS8',true],
    ['gcm','ed25519',null,true,'aes256-gcm@openssh.com'],
  ]) {
    const args = ['-q','-t',type,'-f',join(folder,name)];
    if (type === 'rsa') args.push('-b','2048');
    if (format) args.push('-m',format);
    if (cipher) args.push('-Z',cipher);
    if (!encrypted) args.push('-N','');
    execFileSync('/usr/bin/ssh-keygen', args, { env, stdio:'ignore', timeout:10_000 });
  }
  const pinned = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(pinned) ? pinned : execFileSync('xcrun', ['--show-sdk-path'], { encoding:'utf8' }).trim();
  const root = fileURLToPath(new URL('..', import.meta.url));
  const fixture = join(folder, 'fixture');
  execFileSync('swiftc', ['-sdk',sdk,'-o',fixture,'desktop/PastedIdentity.swift','test/fixtures/pasted-identity.swift'], { cwd:root });
  execFileSync(fixture, [folder], { timeout:30_000 });
});
