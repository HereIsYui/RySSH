import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { querySessionCommand, supportsQuerySession } from '../src/terminal-session.js';

test('keep OpenSSH-configured RemoteCommand, noninteractive modes and disabled TTYs intact', () => {
  const base = 'sessiontype default\nrequesttty auto\nstdinnull no\nforkafterauthentication no\n';
  assert.equal(supportsQuerySession(base), true);
  assert.equal(supportsQuerySession(base.replace('auto', 'true')), true);
  assert.equal(supportsQuerySession(base.replace('auto', 'force')), true);
  for (const option of ['remotecommand remote-management', 'requesttty false', 'sessiontype subsystem',
    'sessiontype none', 'stdinnull yes', 'forkafterauthentication yes']) {
    assert.equal(supportsQuerySession(base + option), false);
  }
  assert.equal(supportsQuerySession(''), false);
});

test('load the interactive Bash profile and leave ordinary shell commands and custom login shells usable', t => {
  const home = mkdtempSync(join(tmpdir(), 'ryssh-query-login-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  writeFileSync(join(home, '.bash_profile'), "export FIXTURE_PROFILE=present\nPS1='ryssh-fixture$ '\n");
  const env = { HOME: home, SHELL: '/bin/bash', PATH: '/usr/bin:/bin', LC_ALL: 'C', TERM: 'dumb', HISTFILE: '/dev/null' };
  const cmd = querySessionCommand();
  assert.equal(cmd.includes('\n'), false);
  const driver = fileURLToPath(new URL('./fixtures/terminal-pty.py', import.meta.url));
  const run = spawnSync('python3', [driver, '/bin/sh', '-c', cmd], { env, encoding: 'utf8', timeout: 20_000 });
  assert.equal(run.status, 0, run.stderr + run.stdout);
  assert.match(run.stdout, /loaded-present/);
  assert.match(run.stdout, /根目录磁盘/);
  const token = '0123456789abcdef'.repeat(2);
  const marked = spawnSync('python3', [driver, '/bin/sh', '-c', querySessionCommand(token)], {
    env: { ...env, TERM: 'xterm-256color' }, encoding: 'utf8', timeout: 20_000,
  });
  assert.equal(marked.status, 0, marked.stderr + marked.stdout);
  assert.ok(marked.stdout.includes('ryssh-fixture$ \u001b]777;ryssh-' + token + '\u0007'));
  assert.ok(!run.stdout.includes(']777;ryssh-'));
  assert.equal(querySessionCommand("unexpected' shell text"), cmd);
  const specialty = join(home, 'custom-login');
  writeFileSync(specialty, '#!/bin/sh\nprintf "special-login(%s)\\n" "$1"\n', { mode: 0o700 });
  const other = spawnSync('/bin/sh', ['-c', cmd], { env: { ...env, SHELL: specialty }, encoding: 'utf8' });
  assert.equal(other.stdout.trim(), 'special-login(-l)');
});

test('desktop Bash tracks cd when the theme replaces PS1 on every prompt with promptvars disabled', t => {
  const home = mkdtempSync(join(tmpdir(), 'ryssh-bash-theme-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const place = join(home, "project 'A'");
  mkdirSync(place);
  writeFileSync(join(home, '.bash_profile'), [
    'shopt -u promptvars',
    'export FIXTURE_PROFILE=present',
    '_fixture_theme() { PS1=$\'theme-host\\nryssh-fixture$ \'; }',
    'PROMPT_COMMAND=_fixture_theme',
  ].join('\n'));
  const token = 'b3'.repeat(16);
  const driver = fileURLToPath(new URL('./fixtures/terminal-pty.py', import.meta.url));
  const result = spawnSync('python3', [driver, '/bin/sh', '-c', querySessionCommand(token)], {
    env: { HOME: home, SHELL: '/bin/bash', TERM: 'xterm-256color', PATH: '/usr/bin:/bin',
      LANG: 'en_US.UTF-8', RYSSH_FIXTURE_DIR: place },
    encoding: 'utf8', timeout: 15000,
  });
  assert.equal(result.status, 0, result.stderr + result.stdout);
  const afterCD = result.stdout.slice(result.stdout.indexOf('cd "$RYSSH_FIXTURE_DIR"'));
  assert.ok(afterCD.includes('ryssh-fixture$ \x1b]777;ryssh-' + token + '\x07'));
  assert.ok(afterCD.includes('\x1b]778;ryssh-' + token + ':' + Buffer.from(place).toString('base64') + '\x07'));
  assert.match(afterCD, /theme-host/);
});

test('desktop zsh reports its editor and directory after login themes replace the multiline prompt and cd', { skip: !process.env.PATH || !existsSync('/bin/zsh') }, t => {
  const home = mkdtempSync(join(tmpdir(), 'ryssh-zsh-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const token = '1a'.repeat(16);
  const place = join(home, "project 'A'");
  mkdirSync(place);
  writeFileSync(join(home, '.zprofile'), 'export FIXTURE_PROFILE=present\n');
  writeFileSync(join(home, '.zshrc'), "PROMPT='ryssh-fixture$ '\n");
  // This late login hook replaces PROMPT every time, removing any marker
  // appended to the theme string by earlier startup files.
  writeFileSync(join(home, '.zlogin'), [
    'autoload -Uz add-zsh-hook',
    "_fixture_theme() { PROMPT=$'%F{green}%n@%m%f [%*] [%~]\\nryssh-fixture$ '; }",
    'add-zsh-hook precmd _fixture_theme',
  ].join('\n'));
  const command = querySessionCommand(token);
  assert.ok(!command.includes('\n'));
  const marker = '\x1b]779;ryssh-' + token + ':';
  const env = { HOME: home, SHELL: '/bin/zsh', TMPDIR: home, TERM: 'xterm-256color',
    PATH: '/usr/bin:/bin', LANG: 'en_US.UTF-8', RYSSH_FIXTURE_DIR: place };
  const driver = fileURLToPath(new URL('./fixtures/terminal-pty.py', import.meta.url));
  const result = spawnSync('python3', [driver, '/bin/sh', '-c', command], { env, encoding: 'utf8', timeout: 15000 });
  assert.equal(result.status, 0, result.stderr + result.stdout);
  assert.match(result.stdout, /loaded-present/);
  assert.ok(result.stdout.includes(marker + 'edit:' + Buffer.from(place).toString('base64') + '\x07'), JSON.stringify(result.stdout));
  assert.ok(result.stdout.includes(marker + 'end\x07'));
  assert.match(result.stdout, /这行中文已拦下，可按 ⌘I 在终端提问/);
  assert.doesNotMatch(result.stdout, /command not found/);
  assert.ok(!readdirSync(home).some(name => name.startsWith('ryssh-zsh.')));
});

test('manual shell records preserve the real exit status and exclude theme output and private history', t => {
  const home = mkdtempSync(join(tmpdir(), 'ryssh-evidence-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  writeFileSync(join(home, '.bash_history'), 'echo unrelated-private-history\n', { mode: 0o600 });
  writeFileSync(join(home, '.bash_profile'), "PS1='ryssh-fixture$ '; HISTCONTROL=ignoreboth; PROMPT_COMMAND='echo theme-$?'");
  writeFileSync(join(home, '.zshrc'), [
    "PROMPT='ryssh-fixture$ '",
    'precmd() { echo theme-primary-$?; }',
    '_fixture_precmd() { echo theme-$?; }',
    'precmd_functions=(_fixture_precmd)',
  ].join('\n'));
  const token = 'cd'.repeat(16);
  const prefix = '\x1b]783;ryssh-' + token + ':';
  const driver = fileURLToPath(new URL('./fixtures/terminal-pty.py', import.meta.url));
  const line = "printf 'fixture-%s\\n' issue >&2; (exit 7)";
  const encoded = Buffer.from(line).toString('base64');
  for (const shell of ['/bin/bash', '/bin/zsh'].filter(existsSync)) {
    const run = spawnSync('python3', [driver, '/bin/sh', '-c', querySessionCommand(token)], {
      env: { HOME: home, SHELL: shell, TERM: 'xterm-256color', PATH: '/usr/bin:/bin', LANG: 'en_US.UTF-8',
        RYSSH_FIXTURE_EVIDENCE: '1' }, encoding: 'utf8', timeout: 10_000,
    });
    assert.equal(run.status, 0, run.stderr + run.stdout);
    assert.ok(!run.stdout.includes(Buffer.from('echo unrelated-private-history').toString('base64')));
    assert.ok(run.stdout.includes(prefix + 'start\x07fixture-issue\r\n'));
    assert.ok(run.stdout.includes(prefix + 'end:7:' + encoded + '\x07'));
    assert.ok(run.stdout.includes('theme-7\r\n'));
    assert.ok(!run.stdout.includes(Buffer.from(' echo private-fixture').toString('base64')));
    if (shell.endsWith('zsh')) {
      assert.ok(run.stdout.includes('fixture-issue\r\n' + prefix + 'output-end\x07'));
    } else {
      assert.ok(run.stdout.includes(prefix + 'repeat:7:\x07'));
    }
  }
});

test('desktop evidence keeps one bounded command and excludes interactive input and credentials', {
  skip: process.platform !== 'darwin',
}, t => {
  const dir = mkdtempSync(join(tmpdir(), 'ryssh-evidence-parser-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fixture = join(dir, 'fixture');
  const compile = spawnSync('swiftc', ['desktop/TerminalCommandEvidence.swift', 'desktop/RemoteCommandResult.swift',
    'test/fixtures/terminal-evidence.swift', '-o', fixture], { encoding: 'utf8' });
  assert.equal(compile.status, 0, compile.stderr);
  const result = spawnSync(fixture, [], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});
