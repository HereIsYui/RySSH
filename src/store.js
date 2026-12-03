import { constants, closeSync, fchmodSync, fstatSync, lstatSync, mkdirSync, openSync, realpathSync, statSync } from 'node:fs';
import { isIP } from 'node:net';
import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { passwordHostname } from './ssh-passwords.js';

const namePattern = /^[\p{L}\p{N}][\p{L}\p{M}\p{N} ._-]{0,127}$/u;
const aliasPattern = /^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$/;
const userPattern = /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}\$?$/;
const unitPattern = /^[A-Za-z0-9_][A-Za-z0-9_.@:-]{0,254}$/;
const hostFields = new Set(['name', 'alias', 'hostname', 'username', 'port', 'identityFile', 'services', 'auth', 'configFile', 'keyLabel']);

function checkedText(value, pattern, label) {
  if (typeof value !== 'string' || value !== value.trim() || !pattern.test(value) || /[\r\n]/.test(value)) {
    throw new Error(`${label}格式无效`);
  }
  return value;
}

function checkedName(value) {
  return checkedText(value, namePattern, '名称').normalize('NFC');
}

export function checkedGroupName(value) {
  if (typeof value !== 'string' || value.length > 512) throw new Error('分组名称格式无效');
  return value.split('/').map(checkedName).join('/');
}

function checkedList(values, validator, label) {
  if (!Array.isArray(values)) throw new Error(`${label}必须是数组`);
  return [...new Set(values.map(validator))];
}

function checkedHostname(value) {
  if (typeof value !== 'string' || !value || value.length > 254 || !/^[A-Za-z0-9_.:%-]+$/.test(value) || /\s/.test(value)) {
    throw new Error('服务器地址格式无效');
  }
  if (isIP(value)) return value;
  const labels = value.replace(/\.$/, '').split('.');
  if (!labels.every(label => /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/.test(label))) {
    throw new Error('服务器地址格式无效');
  }
  return value;
}

function checkedIdentityFile(value) {
  if (typeof value !== 'string' || !(isAbsolute(value) || value.startsWith('~/')) || /[\x00-\x1f\x7f*?\[\]%$]/u.test(value)) {
    throw new Error('私钥文件必须使用本机绝对路径或 ~/ 开头的路径');
  }
  return value;
}

export function checkedHost(host) {
  if (!host || typeof host !== 'object' || Array.isArray(host) || Object.keys(host).some(key => !hostFields.has(key))) {
    throw new Error('服务器资料含有不支持的字段，请勿传入密码或私钥内容');
  }
  if ((host.alias === undefined) === (host.hostname === undefined)) {
    throw new Error('请填写一个 SSH 别名或一个服务器地址');
  }
  const name = checkedName(host.name);
  const alias = host.alias === undefined ? null : checkedText(host.alias, aliasPattern, 'SSH 别名');
  const configFile = host.configFile ?? null;
  if (configFile !== null && (!alias || typeof configFile !== 'string' || !isAbsolute(configFile) || /[\x00-\x1f\x7f]/.test(configFile))) {
    throw new Error('自定义 SSH 配置文件需要具体的 SSH 别名和本机绝对路径');
  }
  const hostname = host.hostname === undefined ? null : checkedHostname(host.hostname);
  const username = host.username === undefined ? null : checkedText(host.username, userPattern, 'SSH 用户名');
  const port = host.port === undefined ? null : host.port;
  if (host.port !== undefined && !(Number.isInteger(port) && port >= 1 && port <= 65535)) {
    throw new Error('SSH 端口必须是 1 到 65535 之间的整数');
  }
  const identityFile = host.identityFile === undefined ? null : checkedIdentityFile(host.identityFile);
  const services = checkedList(host.services === undefined ? [] : host.services, unit => checkedText(unit, unitPattern, '服务名'), '服务列表');
  // Preserve the existing on-disk authentication tag for older inventories.
  const auth = host.auth === 'password' ? 'keychain' : host.auth ?? 'key';
  if (auth !== 'key' && auth !== 'keychain') throw new Error('认证方式必须是 key 或 password');
  if (auth === 'keychain' && (!hostname || !username || identityFile)) {
    throw new Error('密码认证必须直连服务器地址并指定用户名，不能使用 SSH 别名或私钥路径');
  }
  const keyLabel = host.keyLabel ?? null;
  if (keyLabel !== null && (typeof keyLabel !== 'string' || !keyLabel || keyLabel.length > 256 || /[\x00-\x1f\x7f]/.test(keyLabel) || keyLabel.includes('PRIVATE KEY-----'))) {
    throw new Error('密钥名称格式无效');
  }
  return { name, alias, hostname, username, port, identityFile, services, auth, configFile, keyLabel:keyLabel?.normalize('NFC') ?? null };
}

function decodeHost(row) {
  const { services, ...fields } = row;
  if (fields.keyLabel) fields.keyLabel = fields.keyLabel.normalize('NFC');
  const host = Object.fromEntries(Object.entries(fields).filter(([, value]) => value !== null));
  return { ...host, services: JSON.parse(services) };
}

function decodeGroups(rows) {
  const groups = new Map();
  for (const { name, host_name } of rows) {
    if (!groups.has(name)) groups.set(name, { name, hosts: [] });
    if (host_name !== null) groups.get(name).hosts.push(host_name);
  }
  return [...groups.values()];
}

function projectDirectory(value) {
  if (typeof value !== 'string' || !isAbsolute(value)) throw new Error('项目路径必须是绝对路径');
  try {
    const directory = realpathSync(value);
    if (statSync(directory).isDirectory()) return directory;
  } catch {}
  throw new Error('项目路径必须指向已存在的目录');
}

function privateDatabasePath(directory) {
  if (typeof directory !== 'string' || !isAbsolute(directory)) throw new Error('数据目录必须是绝对路径');
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  if (!lstatSync(directory).isDirectory()) throw new Error('数据目录必须是本机目录');
  const directoryFd = openSync(directory, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
  try {
    const info = fstatSync(directoryFd);
    if ((info.mode & 0o077) !== 0 || info.uid !== process.getuid()) {
      throw new Error('请为 RYSSH_HOME 选择本人独享的专用目录（权限 0700）');
    }
  } finally {
    closeSync(directoryFd);
  }
  const path = join(directory, 'ryssh.sqlite3');
  const fd = openSync(path, constants.O_RDWR | constants.O_CREAT | constants.O_NOFOLLOW | constants.O_NONBLOCK, 0o600);
  try {
    const info = fstatSync(fd);
    if (!info.isFile() || info.nlink !== 1) throw new Error('清单路径必须是独立的本机文件');
    fchmodSync(fd, 0o600);
  } finally {
    closeSync(fd);
  }
  return path;
}

export function openStore(directory = process.env.RYSSH_HOME ?? join(homedir(), '.ryssh')) {
  const db = new DatabaseSync(privateDatabasePath(directory));
  try {
    db.exec(`
      PRAGMA busy_timeout = 5000;
      PRAGMA foreign_keys = ON;
      BEGIN IMMEDIATE;
      CREATE TABLE IF NOT EXISTS hosts (
        name TEXT PRIMARY KEY, alias TEXT, hostname TEXT, username TEXT, port INTEGER,
        identityFile TEXT, services TEXT NOT NULL, auth TEXT NOT NULL DEFAULT 'key'
      );
      CREATE TABLE IF NOT EXISTS host_groups (name TEXT PRIMARY KEY);
      CREATE TABLE IF NOT EXISTS members (
        group_name TEXT NOT NULL REFERENCES host_groups(name) ON DELETE CASCADE,
        host_name TEXT NOT NULL REFERENCES hosts(name) ON DELETE CASCADE,
        PRIMARY KEY (group_name, host_name)
      );
      CREATE TABLE IF NOT EXISTS bindings (
        project TEXT NOT NULL,
        group_name TEXT NOT NULL REFERENCES host_groups(name) ON DELETE CASCADE,
        PRIMARY KEY (project, group_name)
      );
    `);
    if (!db.prepare('PRAGMA table_info(hosts)').all().some(column => column.name === 'configFile')) {
      db.exec('ALTER TABLE hosts ADD COLUMN configFile TEXT');
    }
    if (!db.prepare('PRAGMA table_info(hosts)').all().some(column => column.name === 'keyLabel')) {
      db.exec('ALTER TABLE hosts ADD COLUMN keyLabel TEXT');
    }
    db.exec('COMMIT');
  } catch (error) {
    db.close();
    throw error;
  }

  let writing = false;
  function transaction(action) {
    if (writing) return action();
    db.exec('BEGIN IMMEDIATE');
    writing = true;
    try {
      const result = action();
      db.exec('COMMIT');
      return result;
    } catch (error) {
      db.exec('ROLLBACK');
      throw error;
    } finally {
      writing = false;
    }
  }

  const insertHostSql = `
    INSERT INTO hosts (name, alias, hostname, username, port, identityFile, services, auth, configFile, keyLabel)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `;

  function hostValues({ name, alias, hostname, username, port, identityFile, services, auth, configFile, keyLabel }) {
    return [name, alias, hostname, username, port, identityFile, JSON.stringify(services), auth, configFile, keyLabel];
  }

  function changeMembers(name, hostNames, replace, newGroup = false) {
    name = checkedGroupName(name);
    const hosts = checkedList(hostNames, checkedName, '服务器列表');
    transaction(() => {
      const inserted = db.prepare('INSERT INTO host_groups (name) VALUES (?) ON CONFLICT DO NOTHING').run(name);
      if (newGroup && !inserted.changes) throw new Error('同名分组已存在');
      if (replace) db.prepare('DELETE FROM members WHERE group_name = ?').run(name);
      const hasHost = db.prepare('SELECT 1 FROM hosts WHERE name = ?');
      const add = db.prepare('INSERT INTO members (group_name, host_name) VALUES (?, ?) ON CONFLICT DO NOTHING');
      for (const host of hosts) {
        if (!hasHost.get(host)) throw new Error(`服务器不存在：${host}`);
        add.run(name, host);
      }
    });
  }

  function putHost(host) {
    db.prepare(`${insertHostSql}
        ON CONFLICT(name) DO UPDATE SET alias=excluded.alias, hostname=excluded.hostname,
          username=excluded.username, port=excluded.port, identityFile=excluded.identityFile,
          services=excluded.services, auth=excluded.auth, configFile=excluded.configFile, keyLabel=excluded.keyLabel
    `).run(...hostValues(checkedHost(host)));
  }

  const store = {
    transaction,
    putHost,
    passwordTarget(expected, apply = false) {
      const target = checkedHost(expected);
      if (!target.hostname || !target.username || target.alias || target.configFile || target.identityFile || target.keyLabel) {
        throw new Error('批量密码需要无指定密钥的直连账号。');
      }
      return transaction(() => {
        const row = db.prepare('SELECT * FROM hosts WHERE name = ?').get(target.name);
        if (!row || !row.hostname || row.alias || row.configFile || row.identityFile || row.keyLabel ||
            passwordHostname(row.hostname) !== passwordHostname(target.hostname) ||
            row.username !== target.username || (row.port ?? 22) !== (target.port ?? 22)) return 'changed';
        if (row.auth !== target.auth) {
          // Another save for the same account already finished while the
          // credential write was in progress. No configuration write is needed.
          return apply && row.auth === 'keychain' && target.auth === 'key' ? 'ready' : 'changed';
        }
        if (row.auth === 'keychain') return 'ready';
        if (!apply) return 'eligible';
        db.prepare("UPDATE hosts SET auth = 'keychain' WHERE name = ?").run(target.name);
        return 'ready';
      });
    },
    projectCountForGroup(name) {
      return db.prepare('SELECT COUNT(*) AS count FROM bindings WHERE group_name = ?').get(checkedGroupName(name)).count;
    },
    setupProject(project, group, names, additions) {
      transaction(() => {
        // Recheck the selected targets inside the same transaction as the binding.
        const before = new Map(store.listHosts().map(host => [host.name, host]));
        for (const addition of additions) {
          const normalized = checkedHost(addition);
          const existing = before.get(normalized.name);
          if (existing && (!normalized.alias || normalized.alias !== existing.alias || existing.configFile)) {
            throw new Error('主机名称已被其他目标占用：' + normalized.name);
          }
        }
        store.createHosts(additions);
        store.addMembers(group, names);
        store.bindProject(project, [...store.getBinding(project), group]);
      });
    },
    updateHost(name, fields, replace = false) {
      transaction(() => {
        const row = db.prepare('SELECT * FROM hosts WHERE name = ?').get(checkedName(name));
        if (!row) throw new Error('清单中找不到这台主机');
        const next = { ...(replace ? { name: row.name } : decodeHost(row)), ...fields };
        if (fields.alias && fields.hostname) throw new Error('请选择别名或直连地址其中一种');
        if (fields.alias) delete next.hostname;
        if (fields.hostname) delete next.alias;
        if (fields.configFile === undefined && (fields.hostname || (fields.alias && fields.alias !== row.alias))) delete next.configFile;
        if (fields.keyLabel === undefined && row.keyLabel) {
          const unchangedTarget = (next.hostname ?? '').toLowerCase() === (row.hostname ?? '').toLowerCase() &&
            (next.alias ?? null) === row.alias && (next.username ?? null) === row.username &&
            (next.port ?? 22) === (row.port ?? 22) && (next.auth ?? 'key') === 'key';
          if (unchangedTarget) next.keyLabel = row.keyLabel;
          else delete next.keyLabel;
        }
        putHost(next);
      });
    },
    createHosts(hosts) {
      if (!Array.isArray(hosts)) throw new Error('服务器列表必须是数组');
      const values = hosts.map(host => hostValues(checkedHost(host)));
      return transaction(() => {
        const add = db.prepare(`${insertHostSql} ON CONFLICT(name) DO NOTHING`);
        let added = 0;
        for (const row of values) added += add.run(...row).changes;
        return added;
      });
    },
    listHosts() {
      return db.prepare('SELECT * FROM hosts ORDER BY name').all().map(decodeHost);
    },
    removeHost(name) {
      return db.prepare('DELETE FROM hosts WHERE name = ?').run(checkedName(name)).changes > 0;
    },
    setGroup(name, hostNames, newGroup = false) {
      changeMembers(name, hostNames, true, newGroup);
    },
    addMembers(name, hostNames) {
      changeMembers(name, hostNames, false);
    },
    dropMembers(name, hostNames) {
      name = checkedGroupName(name);
      const hosts = checkedList(hostNames, checkedName, '服务器列表');
      transaction(() => {
        if (!db.prepare('SELECT 1 FROM host_groups WHERE name = ?').get(name)) throw new Error('分组不存在');
        const drop = db.prepare('DELETE FROM members WHERE group_name = ? AND host_name = ?');
        for (const host of hosts) drop.run(name, host);
      });
    },
    listGroups() {
      const rows = db.prepare(`
        SELECT g.name, m.host_name FROM host_groups g LEFT JOIN members m ON g.name = m.group_name
        ORDER BY g.name, m.host_name
      `).all();
      return decodeGroups(rows);
    },
    renameGroup(previous, name, hosts) {
      previous = checkedGroupName(previous);
      name = checkedGroupName(name);
      return transaction(() => {
        if (!db.prepare('SELECT 1 FROM host_groups WHERE name = ?').get(previous)) throw new Error('原分组不存在');
        if (name !== previous) {
          if (db.prepare('SELECT 1 FROM host_groups WHERE name = ?').get(name)) throw new Error('同名分组已存在');
          db.prepare('INSERT INTO host_groups (name) VALUES (?)').run(name);
          db.prepare('UPDATE members SET group_name = ? WHERE group_name = ?').run(name, previous);
          db.prepare('UPDATE bindings SET group_name = ? WHERE group_name = ?').run(name, previous);
          db.prepare('DELETE FROM host_groups WHERE name = ?').run(previous);
        }
        if (hosts !== undefined) changeMembers(name, hosts, true);
      });
    },
    removeGroup(name) {
      return db.prepare('DELETE FROM host_groups WHERE name = ?').run(checkedGroupName(name)).changes > 0;
    },
    bindProject(absProjectPath, groupNames, append = false) {
      const project = projectDirectory(absProjectPath);
      const groups = checkedList(groupNames, checkedGroupName, '分组列表');
      transaction(() => {
        if (!append) db.prepare('DELETE FROM bindings WHERE project = ?').run(project);
        const hasGroup = db.prepare('SELECT 1 FROM host_groups WHERE name = ?');
        const add = db.prepare('INSERT INTO bindings (project, group_name) VALUES (?, ?) ON CONFLICT DO NOTHING');
        for (const group of groups) {
          if (!hasGroup.get(group)) throw new Error(`分组不存在：${group}`);
          add.run(project, group);
        }
      });
    },
    getBinding(absProjectPath) {
      return db.prepare('SELECT group_name FROM bindings WHERE project = ? ORDER BY group_name')
        .all(projectDirectory(absProjectPath)).map(row => row.group_name);
    },
    getBoundGroups(absProjectPath) {
      const rows = db.prepare(`
        SELECT b.group_name AS name, m.host_name FROM bindings b
        LEFT JOIN members m ON b.group_name = m.group_name
        WHERE b.project = ? ORDER BY b.group_name, m.host_name
      `).all(projectDirectory(absProjectPath));
      return decodeGroups(rows);
    },
    getBoundHosts(absProjectPath) {
      return db.prepare(`
        SELECT DISTINCT h.* FROM bindings b JOIN members m ON b.group_name = m.group_name
        JOIN hosts h ON m.host_name = h.name WHERE b.project = ? ORDER BY h.name
      `).all(projectDirectory(absProjectPath)).map(decodeHost);
    },
    close() {
      db.close();
    },
  };
  return store;
}
