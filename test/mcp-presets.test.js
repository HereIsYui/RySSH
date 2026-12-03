import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { parse as parseTOML } from 'smol-toml';

test('editor presets preserve the local stdio launch in each client configuration format', {
  skip: process.platform !== 'darwin',
}, t => {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-mcp-presets-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const fixture = join(directory, 'presets');
  const main = join(directory, 'main.swift');
  writeFileSync(main, `import Foundation
let args = CommandLine.arguments
let settings = MCPConnectionSettings(command: args[1], cli: args[2], inventoryPath: args.count == 4 ? args[3] : nil)
var presets = [String: String]()
for client in MCPClient.allCases {
    presets[String(describing: client)] = settings.configuration(for: client)
}
FileHandle.standardOutput.write(try JSONEncoder().encode(presets))
`);
  const root = fileURLToPath(new URL('..', import.meta.url));
  const fallback = '/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk';
  const sdk = existsSync(fallback) ? fallback : execFileSync('xcrun', ['--show-sdk-path'], { encoding: 'utf8' }).trim();
  execFileSync('swiftc', ['-sdk', sdk, 'desktop/MCPClientConfiguration.swift', main, '-o', fixture], { cwd: root });

  const name = 'ryssh-inventory';
  const command = '/Applications/SSH Tools/RySSH.app/Contents/Resources/runtime/node';
  const cli = '/tmp/工具 "A"/runtime/ryssh.js';
  for (const inventory of [undefined, '/tmp/Inventory "开发"']) {
    const args = inventory === undefined ? [command, cli] : [command, cli, inventory];
    const presets = JSON.parse(execFileSync(fixture, args, { encoding: 'utf8' }));
    for (const id of [
      'codex', 'cursor', 'vscode', 'vscodeLocal', 'claudeCode', 'windsurf', 'jetbrains', 'zed', 'trae',
      'codeBuddy', 'qoder', 'antigravity', 'gemini', 'openCode', 'kiro', 'cline', 'continueDev', 'other',
    ]) {
      assert.ok(presets[id], id);
    }
    for (const [id, configuration] of Object.entries(presets)) {
      let entry;
      if (id === 'codex') {
        entry = parseTOML(configuration).mcp_servers[name];
        assert.ok(entry.env_vars.includes('SSH_AUTH_SOCK'));
      } else {
        const json = JSON.parse(configuration);
        if (id === 'openCode') {
          entry = json.mcp.servers[name];
          assert.equal(entry.type, 'local', id);
          assert.deepEqual(entry.command, [command, cli, 'mcp', '--all-hosts'], id);
          assert.equal(entry.environment?.RYSSH_HOME, inventory, id);
          continue;
        }
        if (id === 'other') entry = json;
        else if (id === 'zed') entry = json.context_servers[name];
        else if (id === 'vscodeLocal') entry = json.servers[name];
        else entry = json.mcpServers[name];
        if (id === 'vscode' || id === 'vscodeLocal') assert.equal(entry.type, 'stdio', id);
        if (id === 'vscode') assert.deepEqual(entry.tools, ['*']);
      }
      if (id === 'trae') {
        assert.equal(entry.command, '/usr/bin/env', id);
        assert.deepEqual(entry.args, [command, cli, 'mcp', '--all-hosts'], id);
      } else {
        assert.equal(entry.command, command, id);
        assert.deepEqual(entry.args, [cli, 'mcp', '--all-hosts'], id);
      }
      assert.equal(entry.env?.RYSSH_HOME, inventory, id);
    }
  }
});
