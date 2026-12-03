import { runQuery } from './ssh.js';

// Accept complete numeric report lines only. A login banner, extra terminal
// output or an error from the remote shell must not become the user's answer.
const metrics = {
  uptime: {
    value: /^运行时间：\d{1,12} 天 \d{1,2} 小时 \d{1,2} 分钟 \d{1,2} 秒。$/u,
    missing: '运行时间：无法读取开机时长。',
  },
  load: {
    value: /^平均负载：1 分钟 \d{1,12}(?:\.\d{1,8})?，5 分钟 \d{1,12}(?:\.\d{1,8})?，15 分钟 \d{1,12}(?:\.\d{1,8})?。$/u,
    missing: '平均负载：无法读取最近 1、5、15 分钟的数据。',
  },
  memory: {
    value: /^内存：共 \d{1,12}\.\d{2} GiB，(?:已用 \d{1,12}\.\d{2} GiB（\d{1,3}%），可用|非空闲 \d{1,12}\.\d{2} GiB（含缓存），空闲) \d{1,12}\.\d{2} GiB。$/u,
    missing: '内存：当前系统未提供可用的内存统计。',
  },
  disk: {
    value: /^根目录磁盘：共 \d{1,12}\.\d{2} GiB，已用 \d{1,12}\.\d{2} GiB（\d{1,5}%），可用 -?\d{1,12}\.\d{2} GiB。$/u,
    missing: '根目录磁盘：无法读取容量。',
  },
};

function summarize(kind, output) {
  const lines = output.replaceAll('\r\n', '\n').trimEnd().split('\n');
  const begin = lines.indexOf('RYSSH_STATUS_V1_BEGIN');
  const end = lines.indexOf('RYSSH_STATUS_V1_END');
  const wanted = kind === 'overview' ? Object.keys(metrics) : [kind];
  if (begin < 0 || end !== begin + wanted.length + 1 ||
      lines.lastIndexOf('RYSSH_STATUS_V1_BEGIN') !== begin || lines.lastIndexOf('RYSSH_STATUS_V1_END') !== end) {
    throw new Error('服务器没有返回完整的状态检查结果。');
  }
  const readings = lines.slice(begin + 1, end);
  let available = false;
  for (const [i, key] of wanted.entries()) {
    const { value, missing } = metrics[key];
    if (value.test(readings[i])) available = true;
    else if (readings[i] !== missing) throw new Error('服务器返回的状态数据格式异常，请重试。');
  }
  if (!available) throw new Error(kind === 'overview' ? '未能读取运行时间、负载、内存或根目录磁盘。' : metrics[kind].missing);
  return { summary: readings.join('\n') };
}

export function verifySessionTarget(host, expected) {
  const fields = ['name', 'alias', 'hostname', 'username', 'port', 'auth', 'configFile', 'identityFile'];
  if (!expected || fields.some(key => (host[key] ?? null) !== (expected[key] ?? null))) {
    throw new Error('这台主机的连接资料已更改，请重新打开 SSH 会话并确认。');
  }
}

export async function inspectHost(host, kind, expectedJSON, signal) {
  if (kind !== 'overview' && !Object.hasOwn(metrics, kind)) throw new Error('不支持这个状态检查。');
  let expected;
  try { expected = JSON.parse(expectedJSON); } catch { throw new Error('缺少有效的会话主机资料，请重新打开 SSH 会话。'); }
  verifySessionTarget(host, expected);
  const result = await runQuery(host, 'inspect', { kind }, signal);
  if (!result.ok) throw new Error(result.reason === 'remote_error' ? '服务器未能执行状态检查。' : result.stderr);
  return summarize(kind, result.stdout);
}
