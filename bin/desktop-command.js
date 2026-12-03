// Resolve the route for a reviewed command. The desktop process owns the SSH
// connection. This helper accepts only inventory metadata and cannot run it.
import { checkedHost, openStore } from '../src/store.js';
import { verifySessionTarget } from '../src/inspection.js';
import { passwordEnvironment } from '../src/ssh-passwords.js';
import { resolveIdentityFile, sshArguments } from '../src/ssh.js';

async function readTarget() {
  const chunks = [];
  let length = 0;
  for await (const chunk of process.stdin) {
    length += chunk.length;
    if (length > 128 * 1024) throw new Error('会话资料过长，请重新打开 SSH 会话。');
    chunks.push(chunk);
  }
  try {
    const input = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(Buffer.concat(chunks)));
    if (Object.keys(input).length !== 1 || typeof input.expected?.name !== 'string') throw Error();
    return input.expected;
  } catch {
    throw new Error('缺少有效的会话主机资料。');
  }
}

try {
  const expected = await readTarget();
  const db = openStore();
  let row;
  try { row = db.listHosts().find(item => item.name === expected.name); }
  finally { db.close(); }
  if (!row) throw new Error('清单中找不到这台主机，请重新打开 SSH 会话。');
  verifySessionTarget(row, expected);
  const host = checkedHost(row);
  await resolveIdentityFile(host);
  const route = {
    arguments: sshArguments(host, 'sh -s', false, true),
    environment: host.auth === 'keychain' ? passwordEnvironment(host) : {},
  };
  console.log(JSON.stringify(route));
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
