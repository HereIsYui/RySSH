import { readFileSync } from 'node:fs';

// Only import concrete Host aliases. OpenSSH resolves the rest at connection time.
export function readAliases(path) {
  const aliases = new Map();
  for (const line of readFileSync(path, 'utf8').split(/\r?\n/)) {
    const match = /^\s*Host(?:\s*=\s*|\s+)([^#]*)/i.exec(line);
    if (!match) continue;
    for (const token of match[1].trim().split(/\s+/)) {
      const alias = token.replace(/^"([^"]+)"$/, '$1');
      if (/^[a-z0-9][a-z0-9._-]{0,127}$/i.test(alias)) {
        const key = alias.toLowerCase();
        if (!aliases.has(key)) aliases.set(key, alias);
      }
    }
  }
  return [...aliases.values()];
}
