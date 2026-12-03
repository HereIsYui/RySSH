import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

test('native dialogs use the sheet window, prevent duplicate panels and release the window on cancellation', {
  skip: process.platform !== 'darwin',
}, t => {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-panel-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const fixture = join(directory, 'fixture');
  const pinnedSDK = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(pinnedSDK) ? pinnedSDK : execFileSync('xcrun', ['--show-sdk-path'], { encoding: 'utf8' }).trim();
  const root = fileURLToPath(new URL('..', import.meta.url));
  execFileSync('swiftc', ['-sdk', sdk, '-o', fixture, 'desktop/NativePanels.swift', 'test/fixtures/native-panels.swift'], { cwd: root });
  execFileSync(fixture, { timeout: 10_000 });
});
