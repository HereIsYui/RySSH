import { randomUUID } from 'node:crypto';
import { existsSync, linkSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parse, stringify } from 'smol-toml';

export const cliFile = fileURLToPath(new URL('../bin/ryssh.js', import.meta.url));

function sourceOfBundle(cli) {
  if (typeof cli !== 'string' || !cli.endsWith('.app/Contents/Resources/runtime/bin/ryssh.js')) return null;
  try {
    return JSON.parse(readFileSync(join(dirname(cli), '../ryssh-source.json'), 'utf8'));
  } catch {
    return null;
  }
}

export function mcpConfig(project) {
  const config = { command: process.execPath, args: [cliFile, 'mcp'], cwd: realpathSync(project) };
  if (process.env.RYSSH_HOME) config.env = { RYSSH_HOME: process.env.RYSSH_HOME };
  return config;
}

export function installMcp(project) {
  const expected = { ...mcpConfig(project), env_vars: ['SSH_AUTH_SOCK'] };
  const directory = join(expected.cwd, '.codex');
  mkdirSync(directory, { mode: 0o700, recursive: true });
  if (!lstatSync(directory).isDirectory()) throw new Error('项目中的 .codex 必须是普通目录。');
  const path = join(directory, 'config.toml');
  const info = lstatSync(path, { throwIfNoEntry: false });
  if (info && !info.isFile()) throw new Error('项目的 config.toml 必须是普通文件。');
  const previous = info ? readFileSync(path, 'utf8') : '';
  const config = parse(previous);
  const existing = config.mcp_servers?.ryssh;
  let olderBlock;
  if (existing !== undefined) {
    if (existing.command === expected.command && existing.cwd === expected.cwd &&
        existing.env?.RYSSH_HOME === expected.env?.RYSSH_HOME &&
        JSON.stringify(existing.args) === JSON.stringify(expected.args) && existing.enabled !== false) return path;
    // A locally built desktop app and its source CLI share an inventory.
    const priorCli = existing.args?.[0];
    const thisBuild = sourceOfBundle(cliFile);
    const priorBuild = sourceOfBundle(priorCli);
    const sameOrigin = (thisBuild && thisBuild.cli === priorCli && thisBuild.node === existing.command) ||
      (priorBuild && priorBuild.cli === cliFile && priorBuild.node === process.execPath) ||
      (thisBuild && priorBuild && thisBuild.cli === priorBuild.cli && thisBuild.node === priorBuild.node);
    const ownedFields = Object.keys(existing).every(key => ['command','args','cwd','env_vars','env'].includes(key)) &&
      Object.keys(existing.env ?? {}).every(key => key === 'RYSSH_HOME') &&
      JSON.stringify(existing.env_vars ?? []) === JSON.stringify(expected.env_vars);
    const candidate = stringify({ mcp_servers: { ryssh: existing } }).trim();
    if (sameOrigin && existing.cwd === expected.cwd && existing.args?.length === 2 && existing.args[1] === 'mcp' &&
        existing.env?.RYSSH_HOME === expected.env?.RYSSH_HOME && ownedFields && previous.includes(candidate)) {
      if (priorBuild && !thisBuild && existsSync(existing.command)) return path;
      olderBlock = candidate;
    } else {
      throw new Error('项目中已有不同的 RySSH 配置，请检查 ' + path + '；可用 project config 查看建议配置。');
    }
  }
  const addition = stringify({ mcp_servers: { ryssh: expected } }).trim();
  const next = olderBlock ? previous.replace(olderBlock, () => addition) :
    previous + (previous ? '\n\n' : '') + addition + '\n';
  parse(next); // Reject TOML conflicts before touching an existing configuration.
  const temp = join(directory, '.config-' + randomUUID());
  try {
    writeFileSync(temp, next, { flag: 'wx', mode: info ? info.mode & 0o777 : 0o600 });
    if (info) {
      if (readFileSync(path, 'utf8') !== previous) throw new Error('配置刚被修改，请重新执行。');
      renameSync(temp, path);
    } else {
      linkSync(temp, path);
    }
  } finally {
    if (existsSync(temp)) rmSync(temp);
  }
  return path;
}
