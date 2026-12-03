import { isIP } from 'node:net';
import { parse } from 'csv-parse/sync';
import { checkedGroupName, checkedHost } from './store.js';

const names = {
  label: ['label', 'name', 'title', 'alias', 'host label', 'display name', '名称', '标签', '主机名标签', '主机名称'],
  address: ['address', 'hostname', 'host', 'ip', 'ip address', 'host address', 'server address', '地址', '主机地址', '主机名', '服务器地址', 'IP地址'],
  port: ['port', 'ssh port', '端口', 'ssh端口'],
  user: ['username', 'user', 'login user', 'ssh user', '用户名', '用户', '账号', '登录用户'],
  group: ['group', 'group name', 'parent group', 'group path', 'folder', '分组', '组', '组名', '父组', '分组路径'],
  keyLabel: ['key label', 'key name', 'ssh key label', 'ssh key name', 'ssh key', 'key', 'identity label', '密钥标签', '密钥名称'],
  identityFile: ['identity file', 'identity path', 'private key path', 'private key file', 'ssh key path', 'key path', '私钥路径', '密钥路径', '私钥文件'],
  auth: ['auth', 'auth type', 'auth method', 'authentication', 'authentication type', 'authentication method', '认证', '认证方式', '登录方式'],
  protocol: ['protocol', 'connection type', 'scheme', '协议', '连接协议', '连接类型'],
  route: ['proxy', 'proxy type', 'proxy host', 'proxy enabled', 'proxy jump', 'proxy command', 'proxy address', 'host chain', 'jump host', 'jump server', 'bastion', 'gateway', '代理', '跳板', '跳板机', '主机链'],
  password: ['password', 'passwd', 'ssh password', 'login password', '密码', '登录密码'],
  privateKey: ['private key', 'private key data', 'private key content', 'ssh private key', '私钥', '私钥内容'],
  passphrase: ['passphrase', 'key passphrase', 'private key passphrase', '私钥口令', '密钥口令'],
};

const normalize = (text) => text.trim().normalize('NFKC').toLowerCase().replace(/[\s_.-]+/gu, '');
const fields = new Map(Object.entries(names).flatMap(([key, aliases]) => aliases.map((alias) => [normalize(alias), key])));
const multiColumn = new Set(['password', 'privateKey', 'passphrase', 'route']);
const directRoute = new Set(['', 'none', 'no', 'false', 'off', 'direct', '0', '无', '直连', '否']);
const keyAuth = new Set(['', 'key', 'sshkey', 'publickey', 'privatekey', 'publickeyauthentication', 'agent', 'sshagent', 'default', 'auto', '密钥', '公钥', '私钥']);
const passwordAuth = new Set(['password', 'keychain', 'passwd', '密码', '密码认证', '钥匙串']);
const keyMaterial = /-{2,}\s*(?:BEGIN|END)\s+[^\r\n]*?(?:KEY|CERTIFICATE)|PuTTY-User-Key-File-|b3BlbnNzaC1rZXktdjE|(?:ssh-(?:rsa|ed25519)|ecdsa-sha2-\S+)\s+[A-Za-z0-9+/]{20,}/i;

function headers(row) {
  return row.map((heading) => fields.get(normalize(heading)));
}

function parseRows(text) {
  if (typeof text !== 'string' || text.includes('\0')) throw new Error('请选择 UTF-8 CSV 文本。');
  try {
    return parse(text, { bom: true, skip_empty_lines: true, relax_column_count: true });
  } catch (error) {
    // A parser error can include the entire offending field or record.
    const position = Number.isInteger(error.lines) ? '（第 ' + error.lines + ' 行附近）' : '';
    throw new Error('CSV 引号或分隔符格式有误' + position + '。');
  }
}

function checkedLabel(text) {
  if (typeof text !== 'string' || keyMaterial.test(text) || /[\x00-\x1f\x7f]/.test(text)) {
    throw new Error('公开连接字段格式无效，请勿在其中填写密钥正文。');
  }
  return text;
}

function readRecord(values, { fallbackGroup, identities, warnings }) {
  const get = (key) => values.get(key)?.[0] ?? '';
  const populated = (key) => values.get(key)?.some(Boolean);
  if (populated('password') || populated('passphrase')) warnings.add('检测到密码或口令列，其内容未导入。使用密码的服务器请在 RySSH 中重新录入。');
  if (populated('privateKey')) warnings.add('已跳过 CSV 中的私钥正文。请在 RySSH 的密钥标签旁点「粘贴私钥」或选择本机私钥文件。');
  const protocol = normalize(get('protocol'));
  if (protocol && !['ssh', 'ssh2', 'secureshell'].includes(protocol)) throw new Error('仅支持 SSH 主机。');
  if (values.get('route')?.some((route) => !directRoute.has(normalize(route)))) throw new Error('此主机依赖代理或跳板，请先建立对应 SSH 配置。');

  let hostname = get('address');
  if (hostname.startsWith('[') && hostname.endsWith(']') && isIP(hostname.slice(1, -1)) === 6) hostname = hostname.slice(1, -1);
  const username = get('user');
  const rawLabel = checkedLabel(get('label') || hostname);
  const name = rawLabel.normalize('NFC').replace(/[^\p{L}\p{M}\p{N} ._-]+/gu, ' ')
    .replace(/^[^\p{L}\p{N}]+/u, '').trim();
  const port = get('port') || '22';
  if (!/^\d+$/.test(port)) throw new Error('SSH 端口不是十进制数字。');

  const rawGroup = get('group');
  const group = rawGroup ? checkedGroupName(checkedLabel(rawGroup).split('/').map((part) => part.trim()).join('/')) : fallbackGroup;
  const keyLabel = checkedLabel(get('keyLabel')).normalize('NFC');
  const identity = get('identityFile');
  if (identity) checkedLabel(identity);
  const mapped = keyLabel && identities.get(keyLabel);
  if (mapped) checkedLabel(mapped);
  const identityFile = mapped || identity;
  const method = normalize(get('auth'));
  const usesPassword = passwordAuth.has(method) ||
    (!method && populated('password') && !keyLabel && !identityFile && !populated('privateKey'));
  if (!usesPassword && !keyAuth.has(method)) throw new Error('此认证方式无法映射到密钥或账号密码。');
  if (usesPassword && !username) throw new Error('密码登录缺少用户名，无法配置账号密码登录。');
  if (usesPassword && (keyLabel || identityFile)) throw new Error('密码认证和密钥资料同时出现，请明确所用认证方式。');
  const host = { name, hostname, port: Number(port), auth: usesPassword ? 'keychain' : 'key', services: [] };
  if (username) host.username = username;
  if (identityFile) host.identityFile = identityFile;
  checkedHost(keyLabel ? { ...host, keyLabel } : host);
  if (name !== rawLabel) warnings.add('部分主机名称已替换为 RySSH 支持的字符，请核对预览。');
  if (usesPassword) warnings.add('密码登录需在主机详情中录入密码。');
  if (keyLabel && !identityFile) warnings.add('未匹配本机私钥的密钥标签将使用 ssh-agent 或默认密钥。');
  const target = isIP(hostname) === 6 ? '[' + hostname + ']' : hostname;
  const login = (username ? username + '@' : '') + target + ':' + port;
  const record = { host, groups: group ? [group] : [], login };
  if (keyLabel) record.keyLabel = keyLabel;
  if (!method && !keyLabel && !identityFile && !populated('password') && !populated('privateKey') && !populated('passphrase')) {
    record.previewAuth = 'unspecified';
    warnings.add('未标明登录方式的主机先用本机默认 SSH。如使用密码，请在主机详情切换「账号密码」并录入。');
  }
  return record;
}

/** Only the recognized public columns can become connection data or previews. */
export function parseTermiusCsv(text, { group, identities = new Map() } = {}) {
  const rows = parseRows(text);
  const header = rows.shift();
  if (!header) throw new Error('CSV 文件为空。');
  const columns = headers(header);
  if (!columns.includes('address')) throw new Error('CSV 缺少 Address 或 Hostname 地址列。');
  const singles = columns.filter((field) => field && !multiColumn.has(field));
  if (new Set(singles).size !== singles.length) throw new Error('CSV 有重复含义的表头，请保留一列对应字段。');
  const fallbackGroup = group ? checkedGroupName(group) : '';
  const records = [];
  const warnings = new Set();
  const skipped = [];
  for (const [index, row] of rows.entries()) {
    const rowNumber = '第 ' + (index + 2) + ' 条记录';
    if (row.every((value) => !value.trim())) continue;
    const rowFields = headers(row);
    const knownFields = rowFields.filter(Boolean);
    const sameFields = columns.filter(Boolean).every((field) => knownFields.includes(field));
    if (knownFields.includes('address') && (sameFields || (knownFields.length === row.length && knownFields.includes('label')))) {
      if (row.length === columns.length && rowFields.every((field, i) => field === columns[i])) {
        skipped.push({ name: rowNumber, reason: '重复表头。' });
        continue;
      }
      throw new Error('CSV 中途出现了列顺序不同的表头，请拆分后导入。');
    }
    if (row.length !== columns.length) {
      skipped.push({ name: rowNumber, reason: '列数和表头不一致。' });
      continue;
    }
    const values = new Map();
    for (const [i, field] of columns.entries()) {
      if (field) {
        if (!values.has(field)) values.set(field, []);
        // Secret columns contribute only a presence flag, never their payloads.
        const text = row[i].trim();
        values.get(field).push(['password', 'privateKey', 'passphrase'].includes(field) ? Boolean(text) : text);
      }
    }
    try {
      records.push(readRecord(values, { fallbackGroup, identities, warnings }));
    } catch (error) {
      // Malformed/shifted CSV rows can put credentials in the label column.
      skipped.push({ name: rowNumber, reason: error.message });
    }
  }
  return { records, warnings: [...warnings], skipped };
}
