// The grammar, Bash aliases and reports all come from these local constants.
const subjects = {
  help: ['帮助', '中文帮助', '查询帮助', '怎么用', '能查什么'],
  summary: ['状态', '概况', '运行状态', '怎么样', '运行得怎么样', '现在怎么样', '服务器状态', '主机状态', '系统状态', '服务器概况', '服务器运行状态', '服务器怎么样', '服务器运行得怎么样', '服务器现在怎么样'],
  disk: ['磁盘', '磁盘空间', '磁盘使用情况', '磁盘使用率', '磁盘还有多少', '磁盘还有多少空间', '磁盘剩余多少', '磁盘还剩多少', '磁盘还剩多少空间', '还有多少磁盘空间', '还剩多少磁盘空间', '磁盘用了多少', '磁盘占用', '硬盘空间', '硬盘还有多少空间', '根目录空间', '根目录还剩多少空间'],
  memory: ['内存', '内存状态', '内存用量', '内存使用情况', '内存使用率', '内存占用', '内存用了多少', '用了多少内存', '内存还有多少', '内存还剩多少', '还有多少内存', '还剩多少内存', '剩余内存', '可用内存'],
  uptime: ['运行时间', '在线时长', '开机多久了', '跑了多久', '运行了多久', '运行多久了', '服务器跑了多久', '服务器运行了多久', '服务器开机多久了', '服务器运行多久了'],
  load: ['负载', '系统负载', '平均负载', '服务器负载', '负载情况', '负载怎么样', '负载是多少', '当前负载', '现在的负载', '负载高吗'],
};
const prefixes = ['请帮我看看', '请帮我查一下', '帮我看一下', '帮我查一下', '帮我看看', '帮我查看', '请看一下', '请看看', '请查看', '请查询', '看一下', '查一下', '查看', '查询', '看看', '请问', '帮我', '请'];
const scopes = ['这台服务器现在的', '这台服务器现在', '这台服务器的', '这台服务器', '这台主机的', '这台主机', '服务器现在的', '服务器现在', '服务器的', '服务器', '主机的', '主机', '系统的'];
const splitWords = ['帮我', '服务器', '系统', '主机', '磁盘', '内存', '负载', '运行', '根目录'];

// Shell code below contains no substitutions derived from the question. AWK
// reads only the specified statistics. Numeric fallbacks cover BSD/macOS.
const reports = String.raw`
_ryssh_zh_help() {
  builtin printf '%s\n' '中文状态查询' '  服务器状态            汇总运行时间、平均负载、内存和根目录磁盘' '  帮我看看磁盘还有多少  根目录容量和可用空间' '  内存用了多少          已用和可用内存' '  服务器跑了多久        自开机以来的时长' '  负载怎么样            1、5、15 分钟平均负载'
}
_ryssh_zh_disk() {
  LC_ALL=C command df -Pk / 2>/dev/null | LC_ALL=C command awk '
    NR > 1 && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^-?[0-9]+$/ && $5 ~ /^[0-9]+%$/ {
      printf "根目录磁盘：共 %.2f GiB，已用 %.2f GiB（%s），可用 %.2f GiB。\n", $2/1048576, $3/1048576, $5, $4/1048576
      ok=1; exit
    }
    END { if (!ok) { print "根目录磁盘：无法读取容量。"; exit 1 } }'
}
_ryssh_zh_memory() (
  if LC_ALL=C command awk '
    /^MemTotal:/ && $2 ~ /^[0-9]+$/ && $3=="kB" { total=$2+0 }
    /^MemAvailable:/ && $2 ~ /^[0-9]+$/ && $3=="kB" { avail=$2+0; seen=1 }
    END {
      if (!seen || total<=0 || avail>total) exit 1
      printf "内存：共 %.2f GiB，已用 %.2f GiB（%.0f%%），可用 %.2f GiB。\n", total/1048576, (total-avail)/1048576, 100*(total-avail)/total, avail/1048576
    }' /proc/meminfo 2>/dev/null; then return 0; fi
  total=$(LC_ALL=C command sysctl -n hw.memsize 2>/dev/null)
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  if LC_ALL=C command vm_stat 2>/dev/null | LC_ALL=C command awk -v total="$total" '
    /page size of/ { for (i=1;i<NF;i++) if ($i~/^[0-9]+$/ && $(i+1)~/^bytes/) page=$i+0 }
    /^Pages free:/ { sub(/\.$/,"",$NF); if ($NF~/^[0-9]+$/) { freepages=$NF+0; seen=1 } }
    END {
      free=page*freepages
      if (!seen || page<=0 || total<=0 || free>total) exit 1
      printf "内存：共 %.2f GiB，非空闲 %.2f GiB（含缓存），空闲 %.2f GiB。\n", total/1073741824, (total-free)/1073741824, free/1073741824
    }'; then return 0; fi
  command printf '%s\n' '内存：当前系统未提供可用的内存统计。'
  return 1
)
_ryssh_zh_uptime() (
  if ! seconds=$(LC_ALL=C command awk 'NR==1 && $1~/^[0-9]+([.][0-9]+)?$/ {printf "%.0f", int($1); ok=1} END{if(!ok) exit 1}' /proc/uptime 2>/dev/null); then
    seconds=$(LC_ALL=C command sysctl -n kern.boottime 2>/dev/null | LC_ALL=C command awk -v now="$(command date +%s)" '
      { for(i=1;i+2<=NF;i++) if($i=="sec" && $(i+1)=="=") {
        boot=$(i+2); sub(/,$/,"",boot)
        if (boot~/^[0-9]+$/ && now>=boot+0) printf "%.0f", now-boot
      }}')
  fi
  case "$seconds" in ''|*[!0-9]*) command printf '%s\n' '运行时间：无法读取开机时长。'; return 1 ;; esac
  command printf '运行时间：%d 天 %d 小时 %d 分钟 %d 秒。\n' "$((seconds/86400))" "$((seconds/3600%24))" "$((seconds/60%60))" "$((seconds%60))"
)
_ryssh_zh_load() (
  readings=$(LC_ALL=C command awk 'NR==1 {print $1, $2, $3}' /proc/loadavg 2>/dev/null) ||
    readings=$(LC_ALL=C command sysctl -n vm.loadavg 2>/dev/null | LC_ALL=C command awk '$1=="{" && $5=="}" {print $2, $3, $4}')
  if command printf '%s\n' "$readings" | LC_ALL=C command awk '
    NF==3 && $1~/^[0-9]+([.][0-9]+)?$/ && $2~/^[0-9]+([.][0-9]+)?$/ && $3~/^[0-9]+([.][0-9]+)?$/ {
      printf "平均负载：1 分钟 %s，5 分钟 %s，15 分钟 %s。\n", $1, $2, $3; ok=1; exit
    } END {if (!ok) exit 1}'; then return 0; fi
  command printf '%s\n' '平均负载：无法读取最近 1、5、15 分钟的数据。'
  return 1
)
_ryssh_zh_summary() (
  result=0
  _ryssh_zh_uptime || result=1
  _ryssh_zh_load || result=1
  _ryssh_zh_memory || result=1
  _ryssh_zh_disk || result=1
  return "$result"
)
`;

// The noninteractive inspector uses the same metric collectors as the Bash
// prompt. Only a locally selected collector name can enter the SSH command.
export function inspectionCommand(kind) {
  const collectors = { overview: 'summary', disk: 'disk', memory: 'memory', load: 'load', uptime: 'uptime' };
  if (!Object.hasOwn(collectors, kind)) throw new Error('不支持这个状态检查。');
  const script = reports + "\ncommand printf '%s\\n' RYSSH_STATUS_V1_BEGIN\n_ryssh_zh_" + collectors[kind] +
    "\ncommand printf '%s\\n' RYSSH_STATUS_V1_END";
  return "sh -c '" + script.replaceAll("'", "'\\''") + "'";
}

export function terminalQueryShell() {
  const cases = Object.entries(subjects).map(([id, names]) =>
    '    ' + names.join('|') + ') _ryssh_zh_' + id + ' ;;').join('\n');
  const candidates = [...new Set([...prefixes, ...scopes, ...splitWords, ...Object.values(subjects).flat()])];
  // Quote each constant before appending the wildcard. The input is never
  // interpreted as a shell command, a function name or a pattern.
  const starts = candidates.map(word => "'" + word + "'*").join('|');
  const legacy = ['中文帮助', '怎么用', '服务器状态', '主机状态', '帮我看看磁盘还有多少', '磁盘还有多少', '磁盘空间',
    '内存用了多少', '服务器跑了多久', '负载怎么样', '这台服务器现在还剩多少内存', '查一下服务器的负载', '请问磁盘还剩多少空间'];
  const legacyNames = [...new Set([...legacy.flatMap(word => [word, word + '？', word + '?']), ...prefixes, ...splitWords])];

  return reports + [
    "_ryssh_zh_request() {",
    "  local phrase='' word prefix",
    '  for word do phrase+="$word"; done',
    '  if (( ${#phrase} > 160 )) || [[ $phrase == *[[:cntrl:]]* ]]; then return 2; fi',
    '  phrase=${phrase// /}; phrase=${phrase//　/}',
    '  case "$phrase" in *？) phrase=${phrase%？} ;; *\\?) phrase=${phrase%\\?} ;; *。) phrase=${phrase%。} ;; esac',
    ...[prefixes, scopes].flatMap(words => [
      "  for prefix in " + words.join(' ') + "; do",
      '    if [[ $phrase == "$prefix"* ]]; then phrase=${phrase#"$prefix"}; break; fi',
      "  done",
    ]),
    '  case "$phrase" in',
    cases,
    "    *) builtin printf '%s\\n' '未识别这条状态查询。输入「中文帮助」查看可用问法。'; return 2 ;;",
    "  esac",
    "}",
    "_ryssh_zh_install() {",
    "  local name previous had_aliases=0 copied=0",
    "  if (( BASH_VERSINFO[0] < 4 )); then",
    "    for name in " + legacyNames.map(word => "'" + word + "'").join(' ') + "; do",
    "      if ! builtin type -t -- \"$name\" >/dev/null; then builtin alias \"$name=_ryssh_zh_request '$name'\"; fi",
    "    done",
    "    function _ryssh_zh_installed { :; }",
    "    return 0",
    "  fi",
    "  if builtin declare -F _ryssh_zh_installed >/dev/null; then return 0; fi",
    "  if previous=$(builtin declare -f command_not_found_handle); then",
    '    case "$(builtin declare -pF command_not_found_handle)" in "declare -"*r*" command_not_found_handle") return 0 ;; esac',
    '    if builtin declare -F _ryssh_zh_previous_missing >/dev/null; then return 0; fi',
    // Bash has no function-reference value. Clone the trusted startup-file
    // handler under a private name, with aliases disabled while parsing. No
    // query or query argument ever enters this source stream.
    '    [[ $previous == "command_not_found_handle ()"* ]] || return 0',
    '    if builtin shopt -q expand_aliases; then had_aliases=1; builtin shopt -u expand_aliases; fi',
    '    if builtin source <(builtin printf "%s\\n" "_ryssh_zh_previous_missing${previous#command_not_found_handle}"); then copied=1; fi',
    '    if (( had_aliases )); then builtin shopt -s expand_aliases; fi',
    '    (( copied )) || return 0',
    '  fi',
    "  function command_not_found_handle {",
    '    case "$1" in',
    '      */*) ;;',
    '      ' + starts + ') _ryssh_zh_request "$@"; return $? ;;',
    '    esac',
    '    if builtin declare -F _ryssh_zh_previous_missing >/dev/null; then _ryssh_zh_previous_missing "$@"; return $?; fi',
    "    builtin printf 'bash: %s: command not found\\n' \"$1\" >&2; return 127",
    "  }",
    "  function _ryssh_zh_installed { :; }",
    "}",
    "_ryssh_zh_install",
    "builtin unset -f _ryssh_zh_install",
    "",
  ].join('\n');
}
