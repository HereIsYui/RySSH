import { statSync } from 'node:fs';
import { isAbsolute } from 'node:path';

export function identitySelections(values) {
  const mappings = new Map();
  for (const value of values ?? []) {
    let pair;
    try { pair = JSON.parse(value); } catch {}
    if (!Array.isArray(pair) || pair.length !== 2 || typeof pair[0] !== 'string' || !pair[0] ||
        typeof pair[1] !== 'string' || !isAbsolute(pair[1]) || /[\x00-\x1f\x7f]/.test(pair[1]) ||
        !statSync(pair[1], {throwIfNoEntry:false})?.isFile()) {
      throw new Error('密钥映射需要标签和本机密钥文件的绝对路径。');
    }
    const label = pair[0].normalize('NFC');
    if (mappings.has(label)) throw new Error('同一密钥标签只能选择一个本机文件。');
    mappings.set(label, pair[1]);
  }
  return mappings;
}

// Mappings reference local files. OpenSSH opens them when it authenticates.
export function mapHostKeys(store, mappings, expectedTargets) {
  if (!mappings.size) throw new Error('请选择至少一个密钥标签和文件。');
  return store.transaction(() => {
    const targets = store.listHosts().filter(host =>
      mappings.has(host.keyLabel) && host.hostname && host.auth === 'key' && !host.identityFile);
    if (expectedTargets !== undefined) {
      let expected;
      try { expected = JSON.parse(expectedTargets); } catch {}
      if (!Array.isArray(expected)) throw new Error('主机预览格式无效，请重新核对密钥标签。');
      const current = targets.map(h => [h.keyLabel, h.name, h.hostname, h.username ?? null, h.port ?? 22]);
      const sorted = rows => rows.map(row => JSON.stringify(row)).sort();
      if (JSON.stringify(sorted(expected)) !== JSON.stringify(sorted(current))) {
        throw new Error('这些密钥标签对应的主机已变化，请刷新并重新核对。');
      }
    }
    const labels = new Set();
    for (const host of targets) {
      const file = mappings.get(host.keyLabel);
      store.updateHost(host.name, { identityFile: file });
      labels.add(host.keyLabel);
    }
    return { updated:targets.length, labels:labels.size };
  });
}
