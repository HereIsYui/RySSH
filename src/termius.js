import { createHash } from 'node:crypto';
import { closeSync, constants, fstatSync, openSync, readFileSync, realpathSync } from 'node:fs';
import { extname } from 'node:path';
import { checkedGroupName, checkedHost } from './store.js';
import { parseTermiusCsv } from './termius-csv.js';
import { identitySelections } from './identity-files.js';
import { parseTermiusSsh } from './termius-ssh.js';

function readSource(filename) {
  const path = realpathSync(filename);
  const fd = openSync(path, constants.O_RDONLY | constants.O_NONBLOCK);
  try {
    const info = fstatSync(fd);
    if (!info.isFile() || info.size > 16 * 1024 * 1024) throw new Error('请选择小于 16 MiB 的普通清单文件。');
    const bytes = readFileSync(fd);
    try { return { path, text: new TextDecoder('utf-8', {fatal:true, ignoreBOM:true}).decode(bytes) }; }
    catch { throw new Error('请选择 UTF-8 编码的清单文件。'); }
  } finally { closeSync(fd); }
}

const digest = value => createHash('sha256').update(JSON.stringify(value)).digest('hex');
function connection(host) {
  const normalized = checkedHost(host);
  const { services, keyLabel, ...endpoint } = normalized;
  if (endpoint.hostname) {
    endpoint.hostname = endpoint.hostname.toLowerCase();
    endpoint.port ??= 22;
  }
  return endpoint;
}

function mergeRows(source) {
  const byName = new Map();
  for (const row of source.records) {
    const host = { ...row.host };
    if (row.keyLabel) host.keyLabel = row.keyLabel;
    host.name = checkedHost(host).name;
    const groups = row.groups.map(checkedGroupName);
    const prior = byName.get(host.name);
    if (!prior) {
      byName.set(host.name, { host, groups:new Set(groups), login:row.login, previewAuth:row.previewAuth ?? host.auth, conflict:false });
    } else {
      for (const g of groups) prior.groups.add(g);
      if (digest(connection(prior.host)) !== digest(connection(host)) || prior.host.keyLabel !== host.keyLabel) prior.conflict = true;
    }
  }
  return byName;
}

export function termiusInventory(store, action, options) {
  if (!['preview','import'].includes(action) || !options.file) throw new Error('请选择要预览或导入的清单。');
  if (action === 'import' && !options.snapshot) throw new Error('请先预览，再使用预览的 snapshot 导入。');
  const source = readSource(options.file);
  const csv = extname(source.path).toLowerCase() === '.csv' || /^\s*(?:"?(?:label|address|hostname|name|protocol)"?)\s*[,;]/i.test(source.text);
  const group = checkedGroupName(options.group || 'Termius 导入');
  const identities = csv ? identitySelections(options['identity-map']) : new Map();
  const parsed = csv
    ? parseTermiusCsv(source.text, {group, identities})
    : parseTermiusSsh(source.text, source.path, {group});
  const byName = mergeRows(parsed);
  return store.transaction(() => {
    const oldHosts = new Map(store.listHosts().map(h => [h.name,h]));
    const oldGroups = new Map(store.listGroups().map(g => [g.name,g.hosts]));
    const warnings = new Set(parsed.warnings);
    const hosts = [];
    const accepted = [];
    const groupSet = new Set();
    const keyLabels = new Set();
    const usedFiles = new Set();
    const state = [];
    for (const row of byName.values()) {
      const h = row.host;
      const prior = oldHosts.get(h.name);
      const groups = [...row.groups].sort();
      const previous = prior && connection(prior);
      const next = connection(h);
      // A repeat import may finish an existing, explicitly selected key mapping.
      const enrich = prior && prior.keyLabel && prior.keyLabel === h.keyLabel && !prior.identityFile && h.identityFile;
      const keepMapping = prior?.keyLabel && prior.keyLabel === h.keyLabel && prior.identityFile && !h.identityFile;
      const same = prior && digest(enrich ? {...previous, identityFile:h.identityFile} : previous) ===
        digest(keepMapping ? {...next, identityFile:prior.identityFile} : next);
      const conflict = row.conflict || (prior && (!same || (prior.keyLabel && h.keyLabel && prior.keyLabel !== h.keyLabel)));
      const status = conflict ? 'conflict' : (prior ? 'existing' : 'new');
      if (h.keyLabel) keyLabels.add(h.keyLabel);
      hosts.push({name:h.name,groups,status,keyLabel:h.keyLabel,auth:row.previewAuth,login:conflict ? '同名但连接资料不同，跳过此行' : row.login});
      if (!conflict) {
        for (const g of groups) groupSet.add(g);
        accepted.push({h,groups,prior,enrich});
        if (h.identityFile && identities.get(h.keyLabel) === h.identityFile) usedFiles.add(h.identityFile);
      }
      state.push([next,h.keyLabel,previous,prior?.keyLabel,status,groups]);
    }
    for (const item of parsed.skipped ?? []) hosts.push({name:item.name,status:'skipped',login:item.reason,groups:[]});
    const groups = [...groupSet].sort();
    for (const g of groups) {
      const bindings = store.projectCountForGroup(g);
      const members = oldGroups.get(g) ?? [];
      state.push([g, members, bindings]);
      if (bindings && accepted.some(item => item.groups.includes(g) && !members.includes(item.h.name))) {
        warnings.add('「' + g + '」已绑定 ' + bindings + ' 个项目，本次新增成员会对这些项目可见。');
      }
    }
    const usedIdentityFiles = [...usedFiles].sort();
    const snapshot = digest([state, hosts, [...warnings], usedIdentityFiles, csv ? null : source.text]);
    if (action === 'import') {
      if (options.snapshot !== snapshot) throw new Error('源清单、分组或连接资料已变化，请重新预览。');
      store.createHosts(accepted.filter(x=>!x.prior).map(x=>x.h));
      for (const {h,prior,enrich} of accepted) {
        if (enrich) store.updateHost(h.name, {identityFile:h.identityFile});
        if (prior && h.keyLabel && !prior.keyLabel) store.updateHost(h.name,{keyLabel:h.keyLabel});
      }
      for (const g of groups) store.addMembers(g,accepted.filter(item=>item.groups.includes(g)).map(item=>item.h.name));
    }
    return {snapshot, hosts, groups, warnings:[...warnings], keyLabels:[...keyLabels].sort(), usedIdentityFiles};
  });
}
