import { isAbsolute } from 'node:path';
import { isIP } from 'node:net';
import { checkedGroupName, checkedHost } from './store.js';

const aliasPattern = /^[a-z0-9][a-z0-9._-]{0,252}$/i;
const plainFields = new Set(['hostname', 'user', 'port', 'identityfile']);
const supported = new Set([...plainFields, 'host', 'proxyjump', 'identitiesonly', 'serveraliveinterval',
  'serveralivecountmax', 'connecttimeout', 'tcpkeepalive', 'compression', 'addressfamily']);

// The archived Termius exporter prints one label per Host line, including
// unquoted spaces in labels and IdentityFile paths. Keep the complete value
// as well as the tokens OpenSSH would see. Never ask ssh to evaluate this file.
function argument(source, line) {
  let value = '';
  let word = '';
  let quote = '';
  let started = false;
  const tokens = [];
  for (let i = 0; i < source.length; i++) {
    const ch = source[i];
    if (!quote && ch === '#' && !started) break;
    if (ch === '\\' && i + 1 < source.length && /[\s"'\\#]/.test(source[i + 1])) {
      word += source[++i];
      value += source[i];
      started = true;
    } else if (quote && ch === quote) {
      quote = '';
    } else if (!quote && (ch === '"' || ch === "'")) {
      quote = ch;
      started = true;
    } else if (!quote && /\s/u.test(ch)) {
      if (started) tokens.push(word);
      word = '';
      started = false;
      value += ch;
    } else {
      word += ch;
      value += ch;
      started = true;
    }
  }
  if (quote) throw new Error('第 ' + line + ' 行的引号没有闭合。');
  if (started) tokens.push(word);
  return { value: value.trim(), tokens };
}

function isJumpHost(hop) {
  const match = /^(?:[a-z0-9_][a-z0-9_.-]*@)?(?:[a-z0-9][a-z0-9._-]*|\[([a-f0-9:.]+)\])(?::(\d{1,5}))?$/i.exec(hop);
  if (!match || (match[1] && isIP(match[1]) !== 6)) return false;
  const port = Number(match[2] ?? 22);
  return port > 0 && port <= 65535;
}

function blocks(text) {
  const sections = [];
  let section = { label: '*', tokens: ['*'], options: [], line: 0 };
  sections.push(section);
  let fileUsable = !text.startsWith('\uFEFF');
  for (const [index, raw] of text.split(/\r?\n/).entries()) {
    const line = index + 1;
    const source = raw.trim();
    if (!source || source.startsWith('#')) continue;
    const match = /^([a-z][a-z0-9]*)(?:\s*=\s*|\s+|$)(.*)$/i.exec(source);
    if (!match) throw new Error('第 ' + line + ' 行不是可识别的 SSH 配置。');
    const key = match[1].toLowerCase();
    if (!supported.has(key)) {
      throw new Error('第 ' + line + ' 行的 ' + match[1] + ' 不属于支持的 Termius 导出选项。请使用仅含主机配置的导出文件。');
    }
    const { value, tokens } = argument(match[2], line);
    if (key === 'host') {
      section = { label: value, tokens, options: [], line };
      sections.push(section);
      if (!value) fileUsable = false;
    } else {
      if (tokens.length !== 1) {
        if (key !== 'identityfile' || !value) throw new Error('第 ' + line + ' 行的 SSH 参数格式无效。');
        fileUsable = false;
      }
      if (key === 'proxyjump' && value.toLowerCase() !== 'none' && !value.split(',').every(isJumpHost)) {
        throw new Error('第 ' + line + ' 行的跳板设置需要使用明确的主机别名、地址和端口。');
      }
      section.options.push([key, value]);
    }
  }
  return { sections, fileUsable };
}

function matches(pattern, alias) {
  pattern = pattern.toLowerCase();
  alias = alias.toLowerCase();
  let token = 0;
  let index = 0;
  let star = -1;
  let retry = 0;
  while (index < alias.length) {
    if (pattern[token] === '*') {
      star = token++;
      retry = index;
    } else if (pattern[token] === '?' || pattern[token] === alias[index]) {
      token++;
      index++;
    } else if (star >= 0) {
      token = star + 1;
      index = ++retry;
    } else {
      return false;
    }
  }
  while (pattern[token] === '*') token++;
  return token === pattern.length;
}

function isPattern(block) {
  return block.tokens.some((token) => token.startsWith('!') || /[*?]/.test(token));
}

function effectiveOptions(section, defaults, alias) {
  const options = new Map();
  for (const block of [...defaults, section].sort((a, b) => a.line - b.line)) {
    const applies = block === section || block.line === 0 || block.tokens.some((pattern) =>
      !pattern.startsWith('!') && matches(pattern, alias));
    if (!applies || block.tokens.some((pattern) => pattern.startsWith('!') && matches(pattern.slice(1), alias))) continue;
    for (const [key, value] of block.options) {
      if (!options.has(key)) options.set(key, [value]);
      else if (key === 'identityfile') options.get(key).push(value);
    }
  }
  return options;
}

/**
 * Parse the user-selected Termius CLI sshconfig in memory. Ordinary aliases
 * continue to use this exact file with ssh -F; passwords and keys are not read.
 * Moving or editing that file therefore affects those aliases.
 */
export function parseTermiusSsh(text, absoluteFile, { group } = {}) {
  if (typeof text !== 'string' || text.includes('\0')) throw new Error('请选择 UTF-8 SSH 配置文本。');
  if (typeof absoluteFile !== 'string' || !isAbsolute(absoluteFile) || /[\x00-\x1f\x7f]/u.test(absoluteFile)) {
    throw new Error('SSH 配置文件需要本机绝对路径。');
  }
  const groups = group ? [checkedGroupName(group)] : [];
  const { sections, fileUsable } = blocks(text);
  const records = [];
  const warnings = new Set();
  const skipped = [];
  const names = new Set();
  const defaults = sections.filter((section) => section.line === 0 || isPattern(section));
  const aliases = new Map();
  for (const section of sections.slice(1)) {
    if (isPattern(section)) continue;
    for (const token of new Set(section.tokens.map((item) => item.toLowerCase()))) {
      aliases.set(token, (aliases.get(token) ?? 0) + 1);
    }
  }
  for (const section of sections.slice(1)) {
    const label = section.label;
    if (isPattern(section)) {
      skipped.push({ name: label, reason: '通配或排除规则不是具体服务器。' });
      continue;
    }
    try {
      const useAlias = fileUsable && aliasPattern.test(label) && aliases.get(label.toLowerCase()) === 1;
      const options = effectiveOptions(section, defaults, label);
      const field = (key) => options.get(key)?.[0];
      const address = field('hostname') || label;
      const portText = field('port') ?? '22';
      if (!/^\d+$/.test(portText)) throw new Error('SSH 端口不是十进制数字。');
      const port = Number(portText);
      const login = field('user');
      const identityFile = field('identityfile');
      const name = (label || address).normalize('NFC').replace(/[^\p{L}\p{M}\p{N} ._-]+/gu, ' ')
        .replace(/^[^\p{L}\p{N}]+/u, '').trim();
      const direct = { name, hostname: address, username: login, port, services: [] };
      if (identityFile && identityFile.toLowerCase() !== 'none') direct.identityFile = identityFile;
      // For file-backed aliases OpenSSH handles multiple/relative key paths.
      checkedHost({ ...direct, identityFile: useAlias ? undefined : direct.identityFile });
      if (!useAlias && ([...options.keys()].some((key) => !plainFields.has(key)) ||
          (options.get('identityfile')?.length ?? 0) > 1 || identityFile?.toLowerCase() === 'none')) {
        throw new Error('此标签需要直连，但包含额外 SSH 选项。请给主机设置单个 ASCII 别名后重试。');
      }
      if (names.has(name)) throw new Error('导出文件中显示名称重复，请为该主机另起名称。');
      const host = useAlias ? { name, alias: label, configFile: absoluteFile, services: [] } : direct;
      checkedHost(host);
      names.add(name);
      if (!useAlias) warnings.add('部分主机已根据静态地址、端口及密钥路径转换为直连。');
      if (name !== label && label) warnings.add('部分标签含 RySSH 不支持的字符，已调整显示名称，请核对预览。');
      const destination = isIP(address) === 6 ? '[' + address + ']' : address;
      records.push({ host, groups: [...groups], login: (login ? login + '@' : '') + destination + ':' + port });
    } catch (error) {
      skipped.push({ name: label || ('第 ' + section.line + ' 行'), reason: error.message });
    }
  }
  if (records.some((entry) => entry.host.alias)) warnings.add('SSH 别名持续使用所选配置文件；移动或编辑该文件会影响后续连接。');
  return { records, warnings: [...warnings], skipped };
}
