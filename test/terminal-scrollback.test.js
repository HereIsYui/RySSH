import assert from 'node:assert/strict';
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
  const requests = [];
  const server = createServer(async (req, res) => {
    let body = '';
    for await (const part of req) body += part;
    const input = JSON.parse(body).messages[1].content;
    const payload = input.startsWith('{') ? JSON.parse(input) : { question: input };
    requests.push(payload);
    let content = JSON.stringify({ explanation: '读取当前目录用量。', command: 'du -sh .' });
    if ('stdout' in payload) content = '当前目录占用约 408M。';
    if ('output' in payload) content = payload.exitCode === 0 ? '上条命令成功统计了用量。' : '上条命令找不到指定文件。';
    if (payload.question === '解释刚才的语法错误' && payload.command === 'echo )' && /(?:syntax|parse) error/.test(payload.output)) {
      content = '右括号没有匹配的左括号。';
    }
    if (payload.question === '它指的是哪个文件') {
      const seen = payload.previousTurns?.some(turn => turn.result?.stdout.includes('ryssh-missing-fixture'));
      content = JSON.stringify({ explanation: seen ? '刚才找的是 ryssh-missing-fixture。' : '请先提供文件名。', command: null });
    }
    res.end(JSON.stringify({ choices: [{ message: { content }, finish_reason: 'stop' }] }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
    rmSync(dir, { recursive: true, force: true, maxRetries: 4, retryDelay: 50 });
  });
  const pinned = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  // Match scripts/build-desktop.sh: the fallback only applies to Command Line Tools.
  const selected = (await run('xcrun', ['--sdk', 'macosx', '--show-sdk-path'])).stdout.trim();
  const sdk = selected.startsWith('/Library/Developer/CommandLineTools/') && existsSync(pinned) ? pinned : selected;
  const arch = (await run('uname', ['-m'])).stdout.trim();
  const sources = ['TerminalPane', 'SessionTerminalView', 'TerminalDraft', 'SSHConnectionProgress', 'TerminalConversation', 'TerminalAIRequest', 'AIKeyVault', 'AIModelSettings', 'AICommandClient',
    'RemoteCommandResult', 'TerminalCommandEvidence', 'TerminalConversationMemory', 'ReviewedCommandRunner',
    'DeskStyle', 'Workspace', 'NativePanels', 'BatchPasswordStore', 'ServerInspection'];
  const binary = join(dir, 'fixture');
  await run('swiftc', ['-sdk', sdk, '-target', arch + '-apple-macosx14.0', '-I', products, join(products, 'SwiftTerm.o'),
    ...sources.map(name => 'desktop/' + name + '.swift'), 'test/fixtures/terminal-scrollback.swift', '-o', binary], { cwd: root });
  mkdirSync(join(dir, 'work-phone-backups'));
  writeFileSync(join(dir, '.bash_profile'), "PS1='fixture-host\nqa$ '\n");
  writeFileSync(join(dir, '.zshrc'), "PROMPT='fixture-host\nqa$ '\n");
  for (const shell of ['bash', 'zsh']) {
    requests.length = 0;
    await run(binary, ['http://127.0.0.1:' + server.address().port, dir, shell, process.execPath], { cwd: root, timeout: 24000 });
    const errors = requests.filter(p => p.question === '刚才为什么报错');
    assert.equal(errors.length, 1);
    assert.equal(errors[0].command, 'ls ryssh-missing-fixture');
    assert.notEqual(errors[0].exitCode, 0);
    assert.equal(errors[0].directory, join(dir, 'work-phone-backups'));
    assert.match(errors[0].output, /ryssh-missing-fixture/);
    const followups = requests.filter(p => p.question === '它指的是哪个文件');
    assert.equal(followups.length, 2);
    assert.equal(followups[0].previousTurns, undefined);
    assert.ok(followups[1].previousTurns.some(turn => turn.command === 'ls ryssh-missing-fixture'));
    const reviewed = requests.filter(p => p.question === '解释上一条命令的输出');
    assert.equal(reviewed.length, 1);
    assert.equal(reviewed[0].command, 'du -sh .');
    assert.equal(reviewed[0].exitCode, 0);
    assert.match(reviewed[0].output, /408M/);
  }
});
