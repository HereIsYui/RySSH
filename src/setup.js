import { createInterface } from 'node:readline/promises';
import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { readAliases } from './import-ssh.js';
import { installMcp } from './config.js';
import { managePassword } from './ssh-passwords.js';

export async function setup(db, project) {
  if (!process.stdin.isTTY || !process.stdout.isTTY) throw new Error('向导需要交互终端，脚本可用 host、group、project 命令。');
  const rl = createInterface({ input: process.stdin, output: process.stdout });
  const ask = async (question) => (await rl.question(question)).trim();
  const split = (line) => [...new Set(line.split(/[,，]/).map(part => part.trim()).filter(Boolean))];
  const sshConfig = join(homedir(), '.ssh', 'config');
  let chosen = [];
  let additions = [];
  let passwordHost;
  let group;
  try {
    console.log('正在为项目配置 RySSH：' + project);
    const existing = db.listHosts().map(host => host.name);
    const mode = await ask('1 从 SSH 配置选主机，2 添加地址，3 使用已有清单 [1]：');
    if (mode === '2') {
      const name = await ask('给主机起个名字：');
      const hostname = await ask('主机地址：');
      const username = await ask('SSH 用户名：');
      const port = Number((await ask('SSH 端口 [22]：')) || 22);
      const auth = (await ask('1 密钥或 ssh-agent，2 本机加密密码 [1]：')) || '1';
      if (!['1','2'].includes(auth)) throw new Error('请选择 1 或 2。');
      if (existing.includes(name)) throw new Error('名称已存在，可选择「使用已有清单」。');
      const host = { name, hostname, username, port, services: split(await ask('允许查询的服务，用逗号分隔，可留空：')), auth: auth === '2' ? 'keychain' : 'key' };
      if (host.auth === 'key') {
        const identity = await ask('私钥路径，使用默认密钥或 ssh-agent 可留空：');
        if (identity) host.identityFile = identity;
      } else passwordHost = host;
      additions = [host];
      chosen = [name];
    } else if (mode === '3') {
      console.log('已有服务器：' + existing.join('，'));
      chosen = split(await ask('要加入该项目的主机名称，用逗号分隔：'));
      if (chosen.some(name => !existing.includes(name))) throw new Error('包含清单中没有的主机。');
    } else if (mode === '1' || !mode) {
      if (!existsSync(sshConfig)) throw new Error('未找到 ~/.ssh/config，请重开向导并选 2 添加地址。');
      const aliases = readAliases(sshConfig);
      console.log('可导入的 SSH 别名：' + (aliases.join('，') || '无'));
      chosen = split(await ask('选择要绑定的别名，用逗号分隔：'));
      if (chosen.some(name => !aliases.includes(name))) throw new Error('包含未列出的别名。');
      const services = split(await ask('新主机允许查询的服务，用逗号分隔，可留空：'));
      additions = chosen.map(alias => ({ name: alias, alias, services }));
      const previous = db.listHosts();
      if (chosen.some(alias => previous.some(h => h.name === alias && (h.alias !== alias || h.configFile)))) {
        throw new Error('所选别名与清单中的其他目标重名。请为目标另起名字。');
      }
    } else throw new Error('请选择 1、2 或 3。');
    if (!chosen.length) throw new Error('未选择服务器。');
    group = await ask('要加入哪个服务器组（已有组会保留原成员）：');
    if (!group) throw new Error('请填写组名。');
    const previousMembers = db.listGroups().find(row => row.name === group)?.hosts ?? [];
    console.log('将绑定组「' + group + '」，包含：' + [...new Set([...previousMembers, ...chosen])].join('，'));
    if ((await ask('确认保存并绑定？[y/N]：')).toLowerCase() !== 'y') return;
  } finally {
    rl.close();
  }
  installMcp(project);
  db.setupProject(project, group, chosen, additions);
  if (passwordHost) {
    try {
      managePassword(passwordHost, 'save');
    } catch (error) {
      throw new Error('绑定已保存，密码录入未完成。请在终端运行 host password "' + passwordHost.name + '"。' + error.message);
    }
  }
  console.log('已绑定到项目。新主机请先核对 SSH 指纹，再在此项目的新 Codex 对话里说「列出绑定服务器」。');
}
