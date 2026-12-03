import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

function credentialHelper() {
  const bundled = fileURLToPath(new URL('../../../MacOS/RySSH', import.meta.url));
  if (bundled.endsWith('.app/Contents/MacOS/RySSH')) return bundled;
  const installed = join(homedir(), 'Applications/RySSH.app/Contents/MacOS/RySSH');
  const system = '/Applications/RySSH.app/Contents/MacOS/RySSH';
  const built = fileURLToPath(new URL('../dist/RySSH.app/Contents/MacOS/RySSH', import.meta.url));
  return [installed, system, built].find(path => existsSync(path)) ?? installed;
}

export function passwordHostname(hostname) {
  const zone = hostname.indexOf('%');
  // DNS and IPv6 hex digits are case-insensitive; interface identifiers are not.
  return zone < 0 ? hostname.toLowerCase() : hostname.slice(0, zone).toLowerCase() + hostname.slice(zone);
}

export function passwordAccount(host) {
  if (!['keychain', 'password'].includes(host.auth) || !host.username || !host.hostname || host.alias) {
    throw new Error('密码登录仅用于有明确用户名的直连主机。');
  }
  const target = [host.username, passwordHostname(host.hostname), host.port ?? 22];
  // Legacy scoped keys folded the zone's case. No scoped target may reuse
  // that ambiguous password, even when its current interface is lowercase.
  if (host.hostname.includes('%')) target.unshift('scoped-ipv6-v2');
  return createHash('sha256').update(JSON.stringify(target)).digest('hex');
}

export function passwordEnvironment(host) {
  if (process.platform !== 'darwin') throw new Error('本机加密密码登录需要 macOS。');
  return {
    SSH_ASKPASS_REQUIRE: 'force',
    SSH_ASKPASS: fileURLToPath(new URL('../bin/local-password-askpass.sh', import.meta.url)),
    DISPLAY: 'ryssh',
    LC_ALL: 'C',
    RYSSH_PASSWORD_ACCOUNT: passwordAccount(host),
    RYSSH_CREDENTIAL_HELPER: credentialHelper(),
    RYSSH_PASSWORD_PROMPT: host.username + '@' + host.hostname + "'s password:",
  };
}

export function managePassword(host, operation, input) {
  if (process.platform !== 'darwin') throw new Error('本机加密密码需要 macOS。');
  const account = passwordAccount(host);
  if (operation === 'save' && !process.stdin.isTTY) throw new Error('请在自己的交互终端里录入密码。');
  const options = input === undefined ? { stdio: 'inherit' } : { input, stdio: ['pipe', 'ignore', 'ignore'] };
  const result = spawnSync(credentialHelper(), ['--ssh-credential', operation, account], options);
  if (result.error || result.status !== 0) throw new Error('密码操作未完成，请确认已安装最新版 RySSH。');
}
