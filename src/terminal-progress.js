import { spawn, spawnSync } from 'node:child_process';
import { closeSync, constants, mkdtempSync, openSync, readSync, rmdirSync, unlinkSync, writeSync } from 'node:fs';
import { Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

function diagnosticReporter(report) {
  let phase = 0;
  let sessionChannel;
  let failure;
  let reportedLegacyWarning = false;
  function advance(next, code) {
    if (next <= phase) return;
    phase = next;
    report(code);
  }

  return {
    line(line) {
      // These are OpenSSH's client-side milestones. The terminal stream also
      // carries arbitrary server output and must never supply progress text.
      if (/^debug1: Server host (?:key|certificate): /.test(line)) advance(1, 'verifying');
      else if (/^debug1: (?:SSH2_MSG_SERVICE_ACCEPT received|Authentications that can continue:|Next authentication method:)/.test(line)) advance(2, 'authenticating');
      else if (/^Authenticated to .* using "[a-z0-9-]+"\.$/.test(line)) advance(3, 'starting');
      else if (/^debug1: channel \d+: new session \[client-session\]/.test(line)) {
        sessionChannel ??= /^debug1: channel (\d+):/.exec(line)[1];
      } else if (phase === 3) {
        const accepted = /^debug2: (?:shell|exec|subsystem) request accepted on channel (\d+)\s*$/.exec(line);
        const noReply = /^debug2: channel (\d+): request (?:shell|exec|subsystem) confirm 0$/.exec(line);
        if ((accepted && accepted[1] === sessionChannel) || (noReply && noReply[1] === sessionChannel) ||
            (sessionChannel === undefined && line === 'debug1: Entering interactive session.')) {
          advance(4, 'ready');
        }
      }

      if (/^@\s+WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!/.test(line)) failure = 'host_key_changed';
      else if (/^Host key verification failed\./.test(line)) failure ??= 'host_key_rejected';
      else if (/^(?:[^ ]+: )?Permission denied \([\w,-]+\)\.?$/.test(line) ||
               /^(?:[^ ]+: )?Too many authentication failures/.test(line)) failure ??= 'auth_failed';
      else if (/^ssh: Could not resolve hostname /.test(line)) failure ??= 'dns_error';
      else if (/^Timeout, server .+ not responding\.?$/.test(line)) failure = 'server_unresponsive';
      else if (/^(?:ssh: connect to host .*?: |Connection )(?:Connection )?(?:timed out|Operation timed out)\b/i.test(line)) failure ??= 'timeout';
      else if (/^ssh: connect to host .*?: Connection refused\.?$/.test(line)) failure ??= 'connection_refused';
      else if (/^ssh: connect to host .*?: (?:No route to host|[NH]ost is down|Network is unreachable)\.?$/.test(line)) failure ??= 'unreachable';
      else if (/^(?:(?:shell|exec|subsystem|PTY allocation) request failed|channel \d+: open failed:)/.test(line)) failure ??= 'session_failed';
      else if (!reportedLegacyWarning && /^\*\* WARNING: connection is not using a post-quantum key exchange algorithm\./.test(line)) {
        reportedLegacyWarning = true;
        report('legacy_key_exchange');
      }
    },

    finish(status) {
      const sessionStarted = phase === 4;
      if (status !== 0 && (!sessionStarted || failure === 'server_unresponsive')) report(failure ?? 'failed');
      return sessionStarted;
    },
  };
}

function openDiagnostics() {
  const directory = mkdtempSync(join(tmpdir(), 'ryssh-connection-'));
  const path = join(directory, 'ssh-log');
  let fd;
  let reader;
  function close() {
    if (reader) reader.destroy(); // Socket owns the FIFO descriptor.
    else if (fd !== undefined) closeSync(fd);
    try { unlinkSync(path); } catch (error) { if (error.code !== 'ENOENT') throw error; }
    rmdirSync(directory);
  }
  try {
    const result = spawnSync('/usr/bin/mkfifo', ['-m', '600', path], { stdio: 'ignore' });
    if (result.status !== 0) throw new Error('无法创建 SSH 诊断通道。');
    // Keep a read/write handle so OpenSSH can open its writer immediately.
    // A FIFO bounds memory and avoids writing verbose logs to disk.
    fd = openSync(path, constants.O_RDWR | constants.O_NONBLOCK);
    // Watch the FIFO for readability instead of waking up every idle SSH tab.
    reader = new Socket({ fd, readable: true, writable: false });
    return { fd, path, reader, close };
  } catch (error) {
    close();
    throw error;
  }
}

export function emitConnectionEvent(token, code) {
  try { writeSync(1, `\x1b]782;ryssh-${token}:${code}\x07`); }
  catch (error) { if (!['EIO', 'EPIPE'].includes(error.code)) throw error; }
}

export async function runDesktopConnection(args, env, token) {
  const reporter = diagnosticReporter(code => emitConnectionEvent(token, code));
  const diagnostics = openDiagnostics();
  const { reader } = diagnostics;
  let partial = '';
  let oversized = false;
  function consume(chunk) {
    const pieces = chunk.toString('utf8').split('\n');
    for (const [index, piece] of pieces.entries()) {
      oversized ||= partial.length + piece.length > 8192;
      if (!oversized) partial += piece;
      if (index === pieces.length - 1) break;
      if (!oversized) reporter.line(partial.trimEnd());
      partial = '';
      oversized = false;
    }
  }
  function readBuffered() {
    let data;
    while ((data = reader.read()) !== null) consume(data);
  }
  function drainOnExit() {
    if (reader.destroyed) return;
    // The child can exit before the last readable event. Drain both buffers
    // without waiting for EOF: our own O_RDWR handle keeps a writer open.
    reader.pause();
    readBuffered();
    const chunk = Buffer.alloc(8192);
    for (let attempt = 0; attempt < 8; attempt++) {
      let size;
      try { size = readSync(diagnostics.fd, chunk, 0, chunk.length, null); }
      catch (error) {
        if (error.code === 'EAGAIN' || error.code === 'EWOULDBLOCK') return;
        if (error.code === 'EINTR') continue;
        return;
      }
      if (!size) return;
      consume(chunk.subarray(0, size));
    }
  }
  const signals = ['SIGHUP', 'SIGINT', 'SIGTERM'];
  let child;
  const forward = signal => { child.kill(signal); };
  try {
    child = spawn('/usr/bin/ssh', ['-vv', '-E', diagnostics.path, ...args], { stdio: 'inherit', env });
    reader.on('readable', readBuffered);
    reader.on('error', () => child.kill());
    // Swift closes the PTY's process group. Forward CLI-only termination too
    // and keep the diagnostic pipe alive until the SSH child has stopped.
    for (const signal of signals) process.on(signal, forward);
    const result = await new Promise(resolve => {
      child.once('error', error => resolve({ error }));
      child.once('close', (status, signal) => resolve({ status, signal }));
    });
    drainOnExit();
    if (!oversized && partial) reporter.line(partial.trimEnd());
    return { ...result, sessionStarted: reporter.finish(result.status) };
  } finally {
    for (const signal of signals) process.off(signal, forward);
    diagnostics.close();
  }
}
