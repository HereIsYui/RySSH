import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const exec = promisify(execFile);

// Direct hosts use -F /dev/null. For aliases, ask OpenSSH to resolve Host,
// Match and Include before deciding whether RySSH needs to enable probes.
export async function sessionKeepalive(host, args, env, signal) {
  const enable = ['-o', 'ServerAliveInterval=30'];
  if (!host.alias) return { options: enable, config: '' };
  try {
    const { stdout: config } = await exec('/usr/bin/ssh', ['-G', ...args], {
      env, signal, encoding: 'utf8', timeout: 4000, maxBuffer: 1024 * 1024,
    });
    // With a zero probe count, enabling an interval could itself cause a disconnect.
    const needsInterval = /^serveraliveinterval 0$/m.test(config) && !/^serveralivecountmax 0$/m.test(config);
    return { options: needsInterval ? enable : [], config };
  } catch {
    signal?.throwIfAborted();
    // Let ssh handle the original configuration and report its own diagnostic.
    return { options: [], config: '' };
  }
}
