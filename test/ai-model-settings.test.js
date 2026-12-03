import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

test('model settings isolate keys per normalized endpoint and publish only successful changes', { skip: process.platform !== 'darwin' }, t => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-model-settings-'));
  t.after(() => rmSync(dir, {recursive: true, force: true}));
  const fixture = join(dir, 'fixture');
  const fallback = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(fallback) ? fallback : execFileSync('xcrun', ['--show-sdk-path'], {encoding: 'utf8'}).trim();
  const cwd = fileURLToPath(new URL('..', import.meta.url));
  execFileSync('swiftc', ['-sdk', sdk, 'desktop/AIKeyVault.swift', 'desktop/AIModelSettings.swift', 'test/fixtures/ai-model-settings.swift', '-o', fixture], {cwd});
  execFileSync(fixture);
});
