import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

test('desktop confirmation executes once, pins the recipient, retries interpretation alone and ignores late SSH results', {
  skip: process.platform !== 'darwin',
}, t => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-command-flow-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fixture = join(dir, 'fixture');
  const pinned = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(pinned) ? pinned : execFileSync('xcrun', ['--show-sdk-path'], { encoding: 'utf8' }).trim();
  const root = fileURLToPath(new URL('..', import.meta.url));
  execFileSync('swiftc', ['-sdk', sdk, '-o', fixture, 'desktop/TerminalAIRequest.swift', 'desktop/Workspace.swift',
    'desktop/ServerInspection.swift', 'desktop/ReviewedCommandRunner.swift', 'desktop/RemoteCommandResult.swift', 'desktop/AICommandClient.swift',
    'desktop/TerminalCommandEvidence.swift', 'desktop/TerminalConversationMemory.swift',
    'desktop/AIKeyVault.swift', 'desktop/AIModelSettings.swift', 'desktop/BatchPasswordStore.swift', 'desktop/NativePanels.swift',
    'test/fixtures/reviewed-command-flow.swift'], { cwd: root });
  execFileSync(fixture, { timeout: 5000 });
});
