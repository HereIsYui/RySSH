import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

test('OpenSSH fingerprint prompts open trust confirmation rather than a password field', {
  skip: process.platform !== 'darwin',
}, t => {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-fingerprint-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const root = fileURLToPath(new URL('..', import.meta.url));
  const swift = join(directory, 'main.swift');
  const executable = join(directory, 'fixture');
  const preferredSDK = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(preferredSDK) ? preferredSDK : execFileSync('xcrun', ['--show-sdk-path'], { encoding: 'utf8' }).trim();
  writeFileSync(swift, `for punctuation in ["", ":"] {
    let detail = """
    The authenticity of host 'example.test (192.0.2.7)' can't be established.
    ED25519 key fingerprint is\\(punctuation) SHA256:example
    This key is not known by any other names.
    """
    let prompt = detail + "\\nAre you sure you want to continue connecting (yes/no/[fingerprint])?"
    precondition(SSHAskpassPrompt(prompt, hint: nil) == .trust(detail: detail))
    precondition(SSHAskpassPrompt(prompt, hint: "confirm") == .trust(detail: detail))
    precondition(SSHAskpassPrompt(prompt, hint: "none") == .silent)
}
precondition(SSHAskpassPrompt("ops@example.test's password:", hint: nil) == .secret)
precondition(SSHAskpassPrompt("Enter passphrase for key '/fixture':", hint: nil) == .secret)
let agentPrompt = "Allow use of key fixture?"
precondition(SSHAskpassPrompt(agentPrompt, hint: "confirm") == .confirm(detail: agentPrompt))
`);
  execFileSync('swiftc', ['-sdk', sdk, 'desktop/SSHAskpassPrompt.swift', swift, '-o', executable], { cwd: root });
  execFileSync(executable);
});
