#!/usr/bin/env node
import { parseArgs } from 'node:util';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { readSync, realpathSync } from 'node:fs';
import { installMcp, mcpConfig } from '../src/config.js';
import { identitySelections, mapHostKeys } from '../src/identity-files.js';
import { readAliases } from '../src/import-ssh.js';
import { managePassword } from '../src/ssh-passwords.js';
import { connectTerminal } from '../src/terminal.js';
import { emitConnectionEvent } from '../src/terminal-progress.js';

const help = `RySSH · 服务器清单与本机 MCP

  ryssh setup [--project 路径]                        交互式添加/选择主机并绑定项目
  ryssh host import [--file SSH配置] [--service 服务] 导入具体 Host 别名，保留已存在的条目
  ryssh host add 名称 --alias SSH别名                 添加本机 SSH 配置中的主机
  ryssh host add 名称 --hostname 地址 --user 用户     登记直连主机
     可选 --port 端口 --identity 私钥路径 --auth key|password --service 服务（可多次）
  ryssh host update 名称 [上述选项]                   更新连接资料，保留分组和项目绑定
     --replace 整体替换主机资料；别名可加 --config-file SSH配置
  ryssh host services 名称 [服务 ...]                 替换这台主机允许查询的服务
  ryssh host password 名称 [--forget]                 在本机加密保存或删除密码
  ryssh host map-key 密钥标签 --identity 本机私钥路径    为同一标签下尚未选文件的主机指定私钥
  ryssh host map-keys --mapping '["标签","/本机私钥路径"]'  可重复指定标签，一次保存
  ryssh host connect 名称 [--verify] [--chinese-queries]  打开 SSH；可在 Bash 中使用中文查询
  ryssh host exec 名称 --command 命令 [--cwd 目录] [--timeout 秒] 在远端执行非交互式命令
  ryssh host list | host remove 名称
  ryssh termius preview --file 清单 [--group 默认分组]   预览 Termius CSV 或 OpenSSH 配置
  ryssh termius import --file 清单 --snapshot 预览摘要   确认导入，沿用预览时的分组和密钥映射参数
     可重复 --identity-map '["密钥标签","/绝对路径/私钥文件"]'
  ryssh sftp list 名称 --remote 远端目录
  ryssh sftp upload|download 名称 --remote 远端文件 --local 本机文件 [--overwrite]
  ryssh group add 组名 主机 ...                       加入成员，自动创建分组
  ryssh group drop 组名 主机 ...                      移出指定成员
  ryssh group set 组名 [主机 ...]                     替换全部成员，可创建空组
  ryssh group rename 原组名 新组名                     重命名并保留项目绑定
  ryssh group list | group remove 组名
  ryssh project bind 组名 ... [--project 路径]        替换绑定分组并安装项目 MCP 配置
  ryssh project add-group 组名 [--project 路径]       追加绑定分组并安装项目 MCP 配置
  ryssh project show | project unbind                 查看或清空绑定（可带 --project）
  ryssh project install | project config              安装 Codex 配置或输出通用 MCP 启动参数
  ryssh mcp --all-hosts                               启动 stdio MCP，查询时按名称指定本机清单中的一台服务器
  ryssh mcp [--project 路径]                          兼容原有项目绑定，默认使用当前目录

项目默认为当前目录。无需全局安装，可在仓库运行 npm run ryssh -- <命令>。`;

const option = { type: 'string' };
const flag = { type: 'boolean' };
const services = { type: 'string', multiple: true };
const projectOption = { project: option };

function args(argv, options, min, max = min) {
  const { values, positionals } = parseArgs({ args: argv, options, allowPositionals: true });
  if (positionals.length < min || positionals.length > max) throw new Error('参数数量有误，请运行 ryssh --help。');
  return [values, positionals];
}
const print = value => console.log(JSON.stringify(value, null, 2));
const findHost = (db, name) => {
  const host = db.listHosts().find(entry => entry.name === name.normalize('NFC'));
  if (!host) throw new Error('清单中找不到主机 ' + name);
  return host;
};

// Desktop tabs pin their targets. A plain CLI invocation selects the current inventory entry.
async function sessionHost(db, name, expectedJSON) {
  if (expectedJSON === undefined) return findHost(db, name);
  const { verifySessionTarget } = await import('../src/inspection.js');
  const host = findHost(db, name);
  try {
    verifySessionTarget(host, JSON.parse(expectedJSON));
  } catch (error) {
    if (error instanceof SyntaxError) throw new Error('缺少有效的会话主机资料，请从服务器列表重新打开。');
    throw new Error('这台主机的连接资料已更改，请从服务器列表重新打开。');
  }
  return host;
}

function hostCommand(db, verb, argv) {
  if (verb === 'add' || verb === 'update') {
    const options = { alias: option, hostname: option, user: option, port: option, identity: option, auth: option, service: services, 'config-file': option, 'password-stdin': flag };
    if (verb === 'update') options.replace = flag;
    const [o, [name]] = args(argv, options, 1);
    const host = { name, alias: o.alias, hostname: o.hostname, username: o.user,
      identityFile: o.identity, configFile: o['config-file'], services: o.service, auth: o.auth,
      port: o.port === undefined ? undefined : Number(o.port) };
    const saveHost = () => {
      if (verb === 'update') {
        const fields = Object.fromEntries(Object.entries(host).filter(([key, value]) => key !== 'name' && value !== undefined));
        if (!Object.keys(fields).length) throw new Error('请指定要修改的连接选项。');
        if (fields.identityFile === '') fields.identityFile = undefined;
        db.updateHost(name, fields, o.replace);
      } else if (!db.createHosts([host])) throw new Error('主机名称已存在。');
    };
    if (o['password-stdin']) {
      const secret = Buffer.alloc(8193);
      try {
        let size = 0;
        while (size < secret.length) {
          const sizeRead = readSync(0, secret, size, secret.length - size);
          if (sizeRead === 0) break;
          size += sizeRead;
        }
        if (!size || size > 8192 || secret.subarray(0, size).some(byte => [0, 10, 13].includes(byte))) {
          throw new Error('请输入 SSH 密码，密码不能包含换行或超过 8192 字节。');
        }
        db.transaction(() => {
          saveHost();
          managePassword(findHost(db, name), 'save-stdin', secret.subarray(0, size));
        });
      } finally { secret.fill(0); }
    } else saveHost();
    console.log('已保存 ' + name + (!o['password-stdin'] && ['password', 'keychain'].includes(o.auth) ? '。请用 host password 在本机录入密码。' : ''));
  } else if (verb === 'import') {
    const [o] = args(argv, { file: option, service: services }, 0);
    const configFile = o.file ? realpathSync(o.file) : undefined;
    const aliases = readAliases(configFile || join(homedir(), '.ssh', 'config'));
    const count = db.createHosts(aliases.map(alias => ({ name: alias, alias, configFile, services: o.service ?? [] })));
    console.log('发现 ' + aliases.length + ' 个具体别名，新增 ' + count + ' 台。');
  } else if (verb === 'map-key') {
    const [o, [label]] = args(argv, { identity: option }, 1);
    const mappings = identitySelections([JSON.stringify([label, o.identity])]);
    const { updated } = mapHostKeys(db, mappings);
    console.log('已为 ' + updated + ' 台服务器设置本机密钥文件。');
  } else if (verb === 'map-keys') {
    const [o] = args(argv, { mapping: { type: 'string', multiple: true }, targets: option }, 0);
    print(mapHostKeys(db, identitySelections(o.mapping), o.targets));
  } else if (verb === 'list') {
    args(argv, {}, 0);
    print(db.listHosts());
  } else if (verb === 'services') {
    const [, [name, ...allowed]] = args(argv, {}, 1, Infinity);
    db.updateHost(name, { services: allowed });
    console.log('已更新允许查询的服务。');
  } else if (verb === 'password-target') {
    // Desktop-to-inventory handshake. The password is never part of this protocol.
    const [o, [name]] = args(argv, { hostname: option, user: option, port: option, auth: option, apply: flag }, 1);
    if (!o.hostname || !o.user || !o.auth) throw new Error('请提供目标地址、用户名和当前认证方式。');
    console.log(db.passwordTarget({ name, hostname: o.hostname, username: o.user,
      port: Number(o.port ?? 22), auth: o.auth }, o.apply));
  } else if (verb === 'password') {
    const [o, [name]] = args(argv, { forget: flag }, 1);
    managePassword(findHost(db, name), o.forget ? 'forget' : 'save');
  } else if (verb === 'remove') {
    const [, [name]] = args(argv, {}, 1);
    if (!db.removeHost(name)) throw new Error('没有这台主机。');
    console.log('主机已从清单和分组移除。');
  } else throw new Error('未知 host 命令，请查看 --help。');
}

function groupCommand(db, verb, argv) {
  if (verb === 'list') {
    args(argv, {}, 0);
    print(db.listGroups());
  } else if (verb === 'remove') {
    const [, [name]] = args(argv, {}, 1);
    if (!db.removeGroup(name)) throw new Error('没有这个分组。');
    console.log('分组已移除。');
  } else if (verb === 'rename') {
    const [, [previous, name]] = args(argv, {}, 2);
    db.renameGroup(previous, name);
    console.log('已更新分组 ' + name);
  } else if (['set','add','drop'].includes(verb)) {
    const [options, [name, ...hosts]] = args(argv, verb === 'set' ? { new: flag, from: option } : {}, verb === 'set' ? 1 : 2, Infinity);
    if (verb === 'set' && options.from) db.renameGroup(options.from, name, hosts);
    else if (verb === 'set') db.setGroup(name, hosts, options.new);
    else if (verb === 'drop') db.dropMembers(name, hosts);
    else db.addMembers(name, hosts);
    console.log('已更新分组 ' + name);
  } else throw new Error('未知 group 命令，请查看 --help。');
}

async function main(argv) {
  if (!argv.length || ['help', '--help', '-h'].includes(argv[0])) return console.log(help);
  if (argv[0] === 'mcp') {
    const [o] = args(argv.slice(1), { ...projectOption, 'all-hosts': flag }, 0);
    if (o['all-hosts'] && o.project !== undefined) throw new Error('--all-hosts 和 --project 只能选择一个。');
    if (o.project) process.chdir(realpathSync(resolve(o.project)));
    const { startMcp } = await import('../src/mcp.js');
    return startMcp({ allHosts: o['all-hosts'] });
  }
  const [command, verb, ...rest] = argv;
  if (command === 'project' && ['config','install'].includes(verb)) {
    const [o] = args(rest, projectOption, 0);
    const project = resolve(o.project || '.');
    if (verb === 'config') print(mcpConfig(project));
    else console.log('已配置 Codex MCP：' + installMcp(project));
    return;
  }
  const { openStore } = await import('../src/store.js');
  const db = openStore();
  try {
    if (command === 'host' && verb === 'connect') {
      const [o, [name]] = args(rest, { verify: flag, 'chinese-queries': flag, expected: option }, 1);
      let host;
      try {
        host = await sessionHost(db, name, o.expected);
      } catch (error) {
        if (o.expected === undefined) throw error;
        const token = process.env.RYSSH_CONNECTION_TOKEN;
        if (/^[0-9a-f]{32}$/.test(token ?? '')) emitConnectionEvent(token, 'target_changed');
        throw error;
      }
      return connectTerminal(host, o.verify, o['chinese-queries']);
    }
    if (command === 'host' && verb === 'exec') {
      const [o, [name]] = args(rest, { command: option, cwd: option, timeout: option }, 1);
      if (!o.command) throw new Error('请通过 --command 指定要执行的远端命令。');
      const timeoutSec = o.timeout === undefined ? 60 : Number(o.timeout);
      if (!Number.isInteger(timeoutSec) || timeoutSec < 1 || timeoutSec > 300) {
        throw new Error('超时时间必须是 1 到 300 秒的整数。');
      }
      const controller = new AbortController();
      const cancel = () => controller.abort();
      process.once('SIGTERM', cancel);
      try {
        const { runCommand } = await import('../src/ssh.js');
        const result = await runCommand(findHost(db, name), o.command, {
          cwd: o.cwd, timeoutMs: timeoutSec * 1000, signal: controller.signal,
        });
        print(result);
        if (!result.ok) process.exitCode = result.code || 1;
        return;
      } finally {
        process.off('SIGTERM', cancel);
      }
    }
    if (command === 'host' && verb === 'inspect') {
      const [o, [name]] = args(rest, { kind: option, expected: option }, 1);
      const controller = new AbortController();
      const cancel = () => controller.abort();
      process.once('SIGTERM', cancel);
      try {
        const { inspectHost } = await import('../src/inspection.js');
        return print(await inspectHost(findHost(db, name), o.kind, o.expected, controller.signal));
      } finally {
        process.off('SIGTERM', cancel);
      }
    }
    if (command === 'host') return hostCommand(db, verb, rest);
    if (command === 'termius') {
      const [options] = args(rest, { file: option, group: option, snapshot: option, 'identity-map': { type: 'string', multiple: true } }, 0);
      const { termiusInventory } = await import('../src/termius.js');
      return print(termiusInventory(db, verb, options));
    }
    if (command === 'group') return groupCommand(db, verb, rest);
    if (command === 'sftp' && verb === 'session') {
      const [o, [name]] = args(rest, { expected: option }, 1);
      const { serveSftp } = await import('../src/sftp-session.js');
      return serveSftp(await sessionHost(db, name, o.expected));
    }
    if (command === 'sftp') {
      if (!['list','upload','download'].includes(verb)) throw new Error('SFTP 支持 list、upload 和 download。');
      const opts = { remote: option };
      if (verb !== 'list') opts.local = option;
      if (verb === 'upload') opts.overwrite = flag;
      if (verb === 'download') {
        opts['replace-local'] = flag;
        opts.overwrite = flag;
      }
      const [o, [name]] = args(rest, opts, 1);
      if (verb !== 'list' && (!o.remote || !o.local)) throw new Error('传输需要 --remote 和 --local 文件路径。');
      const { sftpOperation } = await import('../src/sftp.js');
      return print(await sftpOperation(findHost(db, name), verb, o.remote || '.', o.local, {
        replaceLocal: Boolean(o['replace-local'] || o.overwrite),
        overwrite: Boolean(o.overwrite),
      }));
    }
    if (command === 'setup') {
      const [o] = args(argv.slice(1), projectOption, 0);
      const { setup } = await import('../src/setup.js');
      return await setup(db, realpathSync(resolve(o.project || '.')));
    }
    if (command !== 'project') throw new Error('未知命令，请查看 --help。');
    const binding = verb === 'bind' || verb === 'add-group';
    const [o, groups] = args(rest, projectOption, binding ? 1 : 0, binding ? Infinity : 0);
    const project = realpathSync(resolve(o.project || '.'));
    if (verb === 'show') return print({ project, groups: db.getBinding(project), servers: db.getBoundHosts(project).map(h => h.name) });
    if (binding) {
      const known = new Set(db.listGroups().map(g => g.name));
      if (groups.some(name => !known.has(name.normalize('NFC')))) throw new Error('分组未建立，请先用 group add 或 group set 建组。');
      installMcp(project);
    } else if (verb !== 'unbind') throw new Error('未知 project 命令，请查看 --help。');
    db.bindProject(project, groups, verb === 'add-group');
    console.log(groups.length ? '已绑定 ' + groups.join('，') + '。请在此项目打开新的 Codex 对话。' : '已清空项目绑定。');
  } finally {
    db.close();
  }
}

try {
  await main(process.argv.slice(2));
} catch (error) {
  console.error('RySSH：' + error.message);
  process.exitCode = 1;
}
