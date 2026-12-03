import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { terminalQueryShell } from '../src/terminal-queries.js';

test('matches full Chinese status questions and rejects extra instructions or shell fragments', t => {
  const samples = [
    ['服务器状态', 'summary'], ['怎么用', 'help'], ['中文帮助', 'help'],
    ['帮我看看磁盘还有多少', 'disk'], ['内存用了多少', 'memory'], ['服务器跑了多久', 'uptime'],
    ['这台服务器现在还剩多少内存', 'memory'], ['查一下服务器的负载', 'load'],
    ['请问磁盘还剩多少空间？', 'disk'], ['帮我 看看 磁盘 还有多少？', 'disk'],
    ['请问　服务器的运行时间。', 'uptime'], ['负载是多少?', 'load'],
    ['磁盘; echo more', null], ['内存\n还有多少', null], ['内存和磁盘', null],
    ['服务器状态$(id)', null], ['删除磁盘', null], ['   ', null], ['查看'.repeat(200), null],
  ];
  const script = ['summary', 'help', 'disk', 'memory', 'uptime', 'load'].map(id =>
    '_ryssh_zh_' + id + '() { echo ' + id + '; }');
  for (const [question] of samples) {
    // Pass the complete question as a single literal argument to the actual
    // generated Bash parser. A failed match contributes a blank result.
    script.push("answer=$(_ryssh_zh_request '" + question.replaceAll("'", "'\\''") + "') || answer='none'");
    script.push("printf '%s\\n' \"$answer\"");
  }
  const result = fixture(t).run(script.join('\n'));
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.stdout.trimEnd().split('\n'), samples.map(([, expected]) => expected ?? 'none'));
});

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-zh-fixture-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  function mock(name, code) { writeFileSync(join(dir, name), '#!/bin/bash\n' + code + '\n', { mode: 0o700 }); }
  writeFileSync(join(dir, 'meminfo'), 'MemTotal: 4194304 kB\nMemAvailable: 1048576 kB\n');
  writeFileSync(join(dir, 'uptime'), '90061.27 309310.21\n');
  writeFileSync(join(dir, 'loadavg'), '0.23 1.12 2.02 1/132 42\n');
  mock('awk', [
    'args=()',
    'for arg do',
    '  case "$arg" in /proc/*) args+=("$HOME/${arg##*/}");; *) args+=("$arg");; esac',
    'done',
    'exec /usr/bin/awk "${args[@]}"',
  ].join('\n'));
  mock('df', "test \"$*\" = '-Pk /' || exit 1\nprintf '%s\\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' 'volume 10485760 6291456 4194304 60% /'");
  mock('sysctl', 'exit 1');
  mock('vm_stat', 'exit 1');
  mock('date', "printf '%s\\n' 200000");
  return { dir, mock, run(lines, setup = '') {
    const args = ['--noprofile', '--norc'];
    const input = ['shopt -s expand_aliases', setup, terminalQueryShell(), lines].join('\n');
    return spawnSync('/bin/bash', args, {
      input, encoding: 'utf8', cwd: dir, env: { HOME: dir, PATH: dir, LC_ALL: 'C' }, timeout: 6000,
    });
  }};
}

test('Bash renders metrics from isolated Linux fixtures, including literal questions, punctuation and spaces', t => {
  const f = fixture(t);
  const result = f.run(['中文帮助', '服务器状态', '帮我 看看 磁盘 还有多少？', '这台服务器现在还剩多少内存', '查一下服务器的负载', '请问磁盘还剩多少空间？'].join('\n'));
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stderr, '');
  assert.match(result.stdout, /中文状态查询/);
  assert.match(result.stdout, /运行时间：1 天 1 小时 1 分钟 1 秒/);
  assert.equal(result.stdout.match(/平均负载：1 分钟 0\.23，5 分钟 1\.12，15 分钟 2\.02/g)?.length, 2);
  assert.equal(result.stdout.match(/内存：共 4\.00 GiB，已用 3\.00 GiB（75%），可用 1\.00 GiB/g)?.length, 2);
  assert.equal(result.stdout.match(/根目录磁盘：共 10\.00 GiB，已用 6\.00 GiB（60%），可用 4\.00 GiB/g)?.length, 3);

  const unsupported = f.run("查看 温度\n查看 '内存 ; echo QUERY_MARKER'");
  assert.equal(unsupported.status, 2);
  assert.doesNotMatch(unsupported.stdout, /QUERY_MARKER/);
  assert.equal(unsupported.stdout.match(/未识别这条状态查询/g)?.length, 2);
});

test('missing Linux statistics use BSD fixtures or report an unavailable metric while the summary continues', t => {
  const f = fixture(t);
  for (const item of ['uptime', 'meminfo', 'loadavg']) rmSync(join(f.dir, item));
  const missing = f.run('服务器状态');
  assert.equal(missing.status, 1);
  assert.match(missing.stdout, /无法读取开机时长/);
  assert.match(missing.stdout, /当前系统未提供可用的内存统计/);
  assert.match(missing.stdout, /根目录磁盘：共 10\.00 GiB/);

  f.mock('sysctl', [
    'case "$2" in',
    "hw.memsize) echo 4294967296 ;;",
    "kern.boottime) echo '{ sec = 109939, usec = 0 }' ;;",
    "vm.loadavg) echo '{ 2.34 3.45 4.56 }' ;;",
    "*) exit 1 ;;",
    'esac',
  ].join('\n'));
  f.mock('vm_stat', "printf '%s\\n' 'Mach Virtual Memory Statistics: (page size of 16384 bytes)' 'Pages free: 65536.'");
  const result = f.run('服务器状态');
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /运行时间：1 天 1 小时 1 分钟 1 秒/);
  assert.match(result.stdout, /非空闲 3\.00 GiB（含缓存），空闲 1\.00 GiB/);
  assert.match(result.stdout, /平均负载：1 分钟 2\.34，5 分钟 3\.45，15 分钟 4\.56/);
});

test('existing Bash commands take precedence and existing missing-command behavior survives installation', t => {
  const f = fixture(t);
  f.mock('服务器状态', 'echo existing-executable');
  const setup = "alias 中文帮助='echo old-alias'\ncommand_not_found_handle() { printf 'old-handler %s %s\\n' \"$1\" \"$2\"; return 33; }";
  const modern = Number(spawnSync('/bin/bash', ['--noprofile', '--norc', '-c', 'echo "$BASH_VERSINFO"'], { encoding: 'utf8' }).stdout) >= 4;
  const result = f.run([
    '服务器状态', '中文帮助', 'missing_english argument', 'printf "exit %s\\n" "$?"',
    'if (( BASH_VERSINFO[0] >= 4 )); then alias -p; fi',
  ].join('\n'), setup);
  assert.match(result.stdout, /existing-executable\nold-alias\n/);
  if (modern) {
    assert.match(result.stdout, /old-handler missing_english argument\nexit 33/);
    assert.doesNotMatch(result.stdout, /alias 服务器状态/);
  } else {
    assert.match(result.stdout, /exit 127/);
    assert.match(result.stderr, /missing_english/);
  }
});
