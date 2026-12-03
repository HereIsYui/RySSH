import { execFile } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { promisify } from 'node:util';

const run = promisify(execFile);
const root = fileURLToPath(new URL('..', import.meta.url));
const products = join(root, '.build/release');
test('Bash and zsh keep Chinese input, command review and results at the terminal prompt', {
  skip: process.platform !== 'darwin' || (!existsSync(join(products, 'SwiftTerm.o')) && 'Build the macOS desktop app first'),
}, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-scrollback-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const server = createServer(async (req, res) => {
    let body = '';
    for await (const part of req) body += part;
    const input = JSON.parse(body).messages[1].content;
    const content = input.startsWith('{') ? '当前目录占用约 408M。' : JSON.stringify({ explanation: '读取当前目录用量。', command: 'du -sh .' });
    res.end(JSON.stringify({ choices: [{ message: { content }, finish_reason: 'stop' }] }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => { server.closeAllConnections(); server.close(); });
  const pinned = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(pinned) ? pinned : (await run('xcrun', ['--show-sdk-path'])).stdout.trim();
  const arch = (await run('uname', ['-m'])).stdout.trim();
  const sources = ['TerminalPane', 'TerminalDraft', 'SSHConnectionProgress', 'TerminalConversation', 'TerminalAIRequest', 'AIKeyVault', 'AIModelSettings', 'AICommandClient',
    'RemoteCommandResult', 'ReviewedCommandRunner', 'DeskStyle', 'Workspace', 'NativePanels', 'BatchPasswordStore', 'ServerInspection'];
  const binary = join(dir, 'fixture');
  await run('swiftc', ['-sdk', sdk, '-target', arch + '-apple-macosx14.0', '-I', products, join(products, 'SwiftTerm.o'),
    ...sources.map(name => 'desktop/' + name + '.swift'), 'test/fixtures/terminal-scrollback.swift', '-o', binary], { cwd: root });
  mkdirSync(join(dir, 'work-phone-backups'));
  writeFileSync(join(dir, '.bash_profile'), "PS1='fixture-host\nqa$ '\n");
  writeFileSync(join(dir, '.zshrc'), "PROMPT='fixture-host\nqa$ '\n");
  for (const shell of ['bash', 'zsh']) {
    await run(binary, ['http://127.0.0.1:' + server.address().port, dir, shell, process.execPath], { cwd: root, timeout: 18000 });
  }
});
