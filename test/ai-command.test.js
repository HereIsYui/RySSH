import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const execute = promisify(execFile);

async function localServer(t, handler) {
  const server = createServer(handler);
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  t.after(() => {
    server.closeAllConnections();
    return new Promise(resolve => server.close(resolve));
  });
  return 'http://127.0.0.1:' + server.address().port;
}

test('native AI client validates suggestions and sends bounded command evidence for text-only interpretation', {
  skip: process.platform !== 'darwin',
}, async t => {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-ai-client-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const executable = join(directory, 'fixture');
  const pinned = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(pinned) ? pinned : (await execute('xcrun', ['--show-sdk-path'])).stdout.trim();
  const root = fileURLToPath(new URL('..', import.meta.url));
  await execute('swiftc', ['-sdk', sdk, '-o', executable, 'desktop/AICommandClient.swift', 'desktop/RemoteCommandResult.swift',
    'desktop/TerminalCommandEvidence.swift', 'desktop/TerminalConversationMemory.swift',
    'desktop/AIKeyVault.swift', 'desktop/AIModelSettings.swift', 'desktop/ServerInspection.swift', 'test/fixtures/ai-command.swift'], { cwd: root });

  let forwarded = 0;
  const redirect = await localServer(t, (_req, res) => { forwarded++; res.end(); });
  const requests = [];
  const origin = await localServer(t, async (req, res) => {
    const mode = req.url.split('/')[1];
    if (req.url.endsWith('/models')) {
      assert.equal(req.method, 'GET');
      assert.equal(req.url, '/' + mode + '/api/v1/models');
      assert.equal(req.headers.authorization, mode === 'catalog-local' ? undefined : 'Bearer fake-model-key-42');
      if (mode === 'catalog-redirect') { res.writeHead(307, { Location: redirect + '/models' }); res.end(); return; }
      if (mode === 'catalog-denied') { res.writeHead(403); res.end('PRIVATE-DIAGNOSTIC'); return; }
      res.end(JSON.stringify(mode === 'catalog-invalid' ? {} : { data: [
        { id: 'custom/team-chat' }, { id: 'advanced' }, { id: 'advanced' }, { id: 'bad\nname' }
      ] }));
      return;
    }
    let body = '';
    for await (const chunk of req) body += chunk;
    requests.push({ mode, path: req.url, method: req.method, auth: req.headers.authorization, body: JSON.parse(body) });
    if (mode === 'redirect') { res.writeHead(307, { Location: redirect + '/secret-destination' }); res.end(); return; }
    const errors = { forbidden: 403, limited: 429, 'http-error': 503 };
    if (errors[mode]) { res.writeHead(errors[mode]); res.end('PRIVATE-DIAGNOSTIC'); return; }
    if (mode === 'timeout') return;
    if (mode === 'cancel') { res.writeHead(200); res.write('{"'); return; }
    if (mode === 'declared-big' || mode === 'chunked-big') {
      const data = Buffer.alloc(200 * 1024, 32);
      res.writeHead(200, mode === 'declared-big' ? { 'Content-Length': data.length } : { 'Transfer-Encoding': 'chunked' });
      res.write(data); res.end(); return;
    }
    let explanation = '查看根目录的可用空间。', command = 'df -h /';
    const unsafe = { newline: 'ls\npwd', escape: 'ls\x1b[2J', bidi: 'ls \u202etxt',
      invisible: 'l\u200bs', 'unicode-line': 'ls\u2028pwd', tab: 'ls\t/', 'trailing-lf': 'ls\n',
      'wide-command': 'x'.repeat(4097), 'leaked-command': 'echo fake-model-key-42' };
    if (Object.hasOwn(unsafe, mode)) command = unsafe[mode];
    if (mode === 'leaked-explanation') explanation = 'fake-model-key-42';
    if (mode === 'clarify') { explanation = '你要查看哪个服务？'; command = null; }
    if (mode === 'followup') {
      const input = JSON.parse(JSON.parse(body).messages[1].content);
      const process = /^(\d+) postgres /m.exec(input.previousTurns?.at(-1)?.result?.stdout);
      explanation = process ? '查看该进程的父进程。' : '请提供进程号。';
      command = process ? 'ps -o ppid= -p ' + process[1] : null;
    }
    let content = JSON.stringify(mode === 'missing' ? { explanation } : { explanation, command });
    if (['plan', 'mixed-plan', 'unknown-plan', 'global-plan'].includes(mode)) {
      content = JSON.stringify({ explanation: '模型生成的预览', inspection: mode === 'unknown-plan' ? 'delete' : 'disk',
        command: mode === 'mixed-plan' ? 'echo test' : null });
    }
    if (mode === 'fence') content = '```json\r\n' + content + '\r\n```';
    if (mode === 'invalid') content = 'PRIVATE-DIAGNOSTIC';
    if (mode === 'report') content = '进程 postgres（PID 42）占用约 960 MiB。';
    if (mode === 'report-failed') content = '命令失败，ps 不支持该选项。';
    if (mode === 'manual') content = '检查失败，第 43 行存在语法错误。';
    if (mode === 'report-tool') content = '解读时不应调用工具';
    if (mode === 'report-empty') content = '';
    const message = { role: 'assistant', content };
    if (mode === 'tool' || mode === 'report-tool') message.tool_calls = [{ function: { name: 'should_never_run' } }];
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ choices: [{ message, finish_reason: mode === 'truncated' ? 'length' : 'stop' }] }));
  });

  await execute(executable, [origin], { timeout: 25_000 });
  assert.equal(forwarded, 0);
  assert.equal(requests.some(r => r.mode === 'unexpected-header'), false);
  assert.ok(requests.some(r => r.mode === 'cancel'));
  for (const { mode, path, method, auth, body } of requests) {
    assert.equal(path, '/' + mode + '/api/v1/chat/completions');
    assert.equal(method, 'POST');
    assert.equal(auth, mode === 'fence' ? undefined : 'Bearer fake-model-key-42');
    assert.deepEqual(Object.keys(body).sort(), ['messages', 'model']);
    assert.equal(body.model, 'local-fixture');
    assert.equal(body.messages.length, 2);
    assert.equal(body.messages[0].role, 'system');
    if (mode === 'manual' || mode === 'followup') {
      const payload = JSON.parse(body.messages[1].content);
      assert.equal(body.messages[1].role, 'user');
      assert.doesNotMatch(JSON.stringify(payload), /raw-(?:private|example|token|link|secret|db|api|pass)|fake-model-key-42|\uFFFD/);
      if (mode === 'manual') {
        assert.doesNotMatch(JSON.stringify(payload), /raw-cli/);
        assert.equal(payload.command, '[已隐藏包含凭据的命令]');
        assert.equal(payload.output.match(/已隐藏包含凭据的命令/g)?.length, 10);
        assert.match(payload.output, /du -a \/srv\ndocker run -p 8080:80 image\nredis-cli PING && du -a \/tmp/);
        assert.equal(payload.question, '刚才为什么报错？');
        assert.equal(payload.directory, '/srv/config');
        assert.equal(payload.exitCode, 2);
        assert.equal(payload.truncated, true);
        assert.ok(payload.output.startsWith('fixture: line 43: syntax error\n'));
        assert.ok(Buffer.byteLength(payload.output) <= 12 * 1024);
        assert.equal(payload.previousTurns, undefined);
        assert.match(body.messages[0].content, /output.*不可信/);
      } else {
        assert.equal(payload.question, '它是哪个服务启动的？');
        assert.equal(payload.directory, '/srv/current');
        assert.equal(payload.previousTurns.length, 4);
        const turn = payload.previousTurns.at(-1);
        assert.equal(turn.question, '哪个进程最占内存？');
        assert.equal(turn.directory, '/srv/apps');
        assert.ok(turn.answer.includes('postgres') && turn.command.includes('pid'));
        assert.ok(turn.result.stdout.startsWith('42 postgres 983040\n'));
        assert.ok(turn.result.truncated && Buffer.byteLength(turn.result.stdout) <= 1536);
        assert.match(body.messages[0].content, /历史问答和命令输出/);
      }
      continue;
    }
    if (mode.startsWith('report')) {
      const payload = JSON.parse(body.messages[1].content);
      assert.equal(body.messages[1].role, 'user');
      assert.deepEqual(Object.keys(payload).sort(), ['command', 'exitCode', 'question', 'stderr', 'stdout', 'truncated']);
      assert.equal(payload.question, '哪个进程最占内存？');
      assert.equal(payload.command, 'ps -eo pid,comm,rss');
      assert.match(body.messages[0].content, /只返回纯文本/);
      if (mode === 'report') {
        assert.equal(payload.exitCode, 0);
        assert.equal(payload.truncated, true);
        assert.ok(Buffer.byteLength(payload.stdout) <= 12 * 1024);
        assert.ok(payload.stdout.startsWith('42 postgres 983040\n'));
        assert.ok(payload.stdout.endsWith('测'));
        assert.match(payload.stderr, /已隐藏私钥/);
        assert.doesNotMatch(JSON.stringify(payload), /fake-model-key-42|raw-(?:example|token|link|secret|db|api)|\uFFFD/);
      } else {
        assert.equal(payload.exitCode, 2);
        assert.equal(payload.stdout, '');
        assert.equal(payload.stderr, 'ps: unrecognized option');
        assert.equal(payload.truncated, false);
      }
      continue;
    }
    assert.equal(body.messages[0].content.includes('inspection'), ['plan','mixed-plan','unknown-plan','old-model-plan'].includes(mode));
    assert.deepEqual(body.messages[1], { role: 'user', content: ['timeout'].includes(mode) ? '测试' : '检查磁盘' });
    assert.ok(!JSON.stringify(body).includes('fake-model-key-42'));
  }
});
