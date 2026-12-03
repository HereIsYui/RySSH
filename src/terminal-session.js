import { terminalQueryShell } from './terminal-queries.js';

function quote(value) {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

// OpenSSH's -G prints the effective client configuration without starting an
// SSH session. Leave gateways with a configured command or noninteractive
// transport in their original mode.
export function supportsQuerySession(config) {
  const entries = new Map(config.split(/\r?\n/).flatMap(line => {
    const match = /^(\S+)\s+(.*)$/.exec(line);
    return match ? [[match[1].toLowerCase(), match[2]]] : [];
  }));
  return entries.get('sessiontype') === 'default' && !entries.has('remotecommand') &&
    ['auto', 'true', 'yes', 'force'].includes(entries.get('requesttty')) &&
    entries.get('stdinnull') !== 'yes' && entries.get('forkafterauthentication') !== 'yes';
}

export function plainShellEvent(token) {
  return `779;ryssh-${token}:plain`;
}

// zsh needs a startup file to install a hook after themes configure PROMPT.
// Forward login files to the original ZDOTDIR and remove the bootstrap files
// before showing the first prompt. No user startup file is modified.
function zshLauncher(token, fallback) {
  const restore = 'if [[ $_ryssh_set == 1 ]]; then export ZDOTDIR=$_ryssh_dir; else unset ZDOTDIR; fi';
  const load = name => restore + '\n[[ ! -r ${ZDOTDIR:-$HOME}/.' + name + ' ]] || source "${ZDOTDIR:-$HOME}/.' + name + '"\n';
  const resume = '_ryssh_set=${+ZDOTDIR}; _ryssh_dir=${ZDOTDIR:-$HOME}; export ZDOTDIR=$_ryssh_tmp';
  const setup = [
    'umask_saved=$(umask); umask 077',
    '_ryssh_tmp=$(mktemp -d "${TMPDIR:-/tmp}/ryssh-zsh.XXXXXXXX") || { ' + fallback + '; }',
    'export _ryssh_tmp _ryssh_set=${+ZDOTDIR} _ryssh_dir=${ZDOTDIR:-$HOME}',
  ];
  for (const name of ['zshenv', 'zprofile', 'zshrc']) {
    let file = load(name);
    if (name !== 'zshrc') file += resume;
    else file += [
      '[[ ${HISTFILE-} != "$_ryssh_tmp/.zsh_history" ]] || HISTFILE=${ZDOTDIR:-$HOME}/.zsh_history',
      'command rm -f -- "$_ryssh_tmp"/.{zshenv,zprofile,zshrc}; command rmdir -- "$_ryssh_tmp"',
      'unset _ryssh_tmp _ryssh_set _ryssh_dir',
      '_ryssh_before_command() {',
      '  _ryssh_command=$1; builtin printf "\\033]783;ryssh-' + token + ':start\\007" > /dev/tty',
      '}',
      // zsh draws the end-of-line mark before the user's precmd/theme hooks.
      // Put a zero-width boundary there to exclude both from command output.
      'if [[ -o promptpercent && -o promptsp && -o promptcr ]]; then',
      '  PROMPT_EOL_MARK=$\'%{\\033]783;ryssh-' + token + ':output-end\\007%}\'"${PROMPT_EOL_MARK-%B%S%#%s%b}"',
      'fi',
      '_ryssh_before_prompt() {',
      '  local code=$? encoded=',
      '  if [[ -n $_ryssh_command && $_ryssh_command != [[:space:]]* && $_ryssh_command != *$\'\\n\'* ]] && (( ${#_ryssh_command} <= 2048 )); then',
      '    encoded=$(builtin printf %s "$_ryssh_command" | command base64 | command tr -d "\\r\\n")',
      '  fi',
      '  _ryssh_command=',
      '  builtin printf "\\033]783;ryssh-' + token + ':end:%s:%s\\007\\033]780;ryssh-' + token + '\\007" "$code" "$encoded" > /dev/tty',
      '  return "$code"',
      '}',
      'autoload -Uz add-zsh-hook; add-zsh-hook preexec _ryssh_before_command',
      'precmd_functions=(_ryssh_before_prompt ${precmd_functions[@]})',
      '_ryssh_editor_start() {',
      '  emulate -L zsh',
      '  [[ $CONTEXT == start && -z $BUFFER ]] || return 0',
      '  local dir=$(builtin printf %s "$PWD" | command base64 | command tr -d "\\r\\n")',
      '  builtin printf "\\033]779;ryssh-' + token + ':edit:%s\\007" "$dir" > /dev/tty',
      '}',
      '_ryssh_editor_end() {',
      // A parse error never reaches preexec. Only the top-level editor's
      // completed single line is eligible, never vared or continued input.
      '  _ryssh_command=',
      '  if [[ $CONTEXT == start && -z $PREBUFFER && -n $BUFFER && $BUFFER != [[:space:]]* && $BUFFER != *$\'\\n\'* ]] && (( ${#BUFFER} <= 2048 )); then',
      '    _ryssh_command=$BUFFER',
      '  fi',
      '  builtin printf "\\033]779;ryssh-' + token + ':end\\007" > /dev/tty',
      '}',
      // A custom widget can still place text in ZLE outside the desktop
      // input path. Never turn shell-supplied text into an AI request.
      '_ryssh_accept() {',
      '  emulate -L zsh; setopt extendedglob',
      '  if [[ $CONTEXT == start && ${BUFFER##[[:space:]]#} == [一-鿿]* && $BUFFER != *$\'\\n\'* ]] && (( ${#BUFFER} <= 8192 )); then',
      '    builtin printf "\\n%s\\n" "这行中文已拦下，可按 ⌘I 在终端提问。" > /dev/tty',
      '    BUFFER=""',
      '  fi',
      '  zle _ryssh_saved_accept -- "$@"',
      '}',
      'zle -A accept-line _ryssh_saved_accept && zle -N accept-line _ryssh_accept',
      'autoload -Uz add-zle-hook-widget',
      'add-zle-hook-widget line-finish _ryssh_editor_end && add-zle-hook-widget line-init _ryssh_editor_start',
    ].join('\n');
    setup.push('builtin printf %s ' + quote(file) + ' > "$_ryssh_tmp/.' + name + '" || { ' + fallback + '; }');
  }
  setup.push('umask "$umask_saved"; export ZDOTDIR=$_ryssh_tmp; exec "$SHELL" -il');
  const encoded = Buffer.from(setup.join('; ')).toString('base64');
  return 'exec "$SHELL" -fc "$(printf %s ' + encoded + ' | base64 -d)"';
}

function bashPromptHook(token) {
  // Themes can rebuild PS1 on every prompt. Run after their hooks, and
  // publish PWD directly so detection also works with promptvars disabled.
  const end = quote(String.raw`\[\e]777;ryssh-${token}\a\]`);
  return `_ryssh_history_ready=
_ryssh_finish_command() {
  local code=$? entry encoded= line serial tag=end
  entry=$(HISTTIMEFORMAT= builtin history 1)
  if [[ $entry =~ ^[[:blank:]]*([0-9]+)[*\\ ][[:blank:]](.*)$ ]]; then
    serial=\${BASH_REMATCH[1]} line=\${BASH_REMATCH[2]}
    if [[ -o history && $_ryssh_history_ready == 1 && $line != [[:space:]]* && $line != *$'\\n'* ]] && (( \${#line} <= 2048 )); then
      if [[ $serial != "\${_ryssh_previous_history-}" ]]; then
        encoded=$(builtin printf %s "$line" | command base64 | command tr -d '\\r\\n')
      elif [[ :\${HISTCONTROL-}: == *:ignoredups:* || :\${HISTCONTROL-}: == *:ignoreboth:* ]]; then
        # Compare the last local record with the visible submitted line.
        # Never retransmit a previous command from the user's history file.
        tag=repeat
      fi
    fi
    _ryssh_previous_history=$serial
  fi
  _ryssh_history_ready=1
  builtin printf '\\033]783;ryssh-${token}:%s:%s:%s\\007' "$tag" "$((code & 255))" "$encoded" > /dev/tty
  return "$code"
}
_ryssh_mark_prompt() {
  local status=$? end=${end} directory
  directory=$(builtin printf %s "$PWD" | command base64 | command tr -d '\\r\\n')
  builtin printf '\\033]780;ryssh-${token}\\007\\033]778;ryssh-${token}:%s\\007' "$directory"
  PS1="\${PS1//"$end"/}$end"
  _ryssh_command_armed=1
  return "$status"
}
if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
  PS0=\${PS0-}$'\\033]783;ryssh-${token}:start\\007'
elif [[ -z $(trap -p DEBUG) ]]; then
  trap 'if [[ $_ryssh_command_armed == 1 ]]; then _ryssh_command_armed=; builtin printf "\\033]783;ryssh-${token}:start\\007" > /dev/tty; fi' DEBUG
fi
if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
  PROMPT_COMMAND=(_ryssh_finish_command "\${PROMPT_COMMAND[@]}" _ryssh_mark_prompt)
else
  PROMPT_COMMAND=_ryssh_finish_command$'\\n'"\${PROMPT_COMMAND-}"$'\\n'_ryssh_mark_prompt
fi`;
}

export function querySessionCommand(promptToken) {
  // Mark the end of the primary prompt only for the requesting desktop
  // terminal. Readline excludes the marker from its column calculations.
  const marked = typeof promptToken === 'string' && /^[a-f0-9]{32}$/.test(promptToken);
  const fallback = (marked ? "printf '\\033]%s\\007' " + quote(plainShellEvent(promptToken)) + '; ' : '') +
    'exec "${SHELL:-/bin/sh}" -l';
  // A login normally reads the first readable user profile; Ubuntu's
  // default .profile sources .bashrc for Bash. Bare HOME fixtures and users
  // with only .bashrc should also retain their usual interactive setup.
  const legacyNotice = `if builtin declare -F _ryssh_zh_installed >/dev/null; then
  builtin printf '%s\\n' 'RySSH 中文查询已就绪，试试「服务器状态」。'
else
  builtin printf '%s\\n' 'RySSH 已打开普通 SSH 会话，当前 Bash 设置未能启用中文查询。'
fi`;
  const rc = `exec 9<&-
if [[ -r /etc/profile ]]; then . /etc/profile; fi
if [[ -r ~/.bash_profile ]]; then . ~/.bash_profile
elif [[ -r ~/.bash_login ]]; then . ~/.bash_login
elif [[ -r ~/.profile ]]; then . ~/.profile
elif [[ -r ~/.bashrc ]]; then . ~/.bashrc
fi
${marked ? '' : terminalQueryShell()}
case "\${LC_ALL:-\${LC_CTYPE:-\${LANG:-C}}}" in
  C|POSIX)
    builtin bind 'set input-meta on' 2>/dev/null
    builtin bind 'set convert-meta off' 2>/dev/null
    builtin bind 'set output-meta on' 2>/dev/null ;;
esac
${marked ? '' : legacyNotice}
${marked ? bashPromptHook(promptToken) : ''}
`;
  // Packing our constant startup text keeps the SSH request on one line,
  // including when the user's login shell parses it with fish or csh.
  const encoded = Buffer.from(rc, 'utf8').toString('base64');
  // Older Bash reads at most fstat(fd).st_size for an rcfile. Fill the
  // anonymous here-string before exec so it cannot see an empty writer pipe.
  const bashStart = 'startup=$(command printf %s ' + encoded + ' | command base64 -d) || { ' + fallback + '; }; ' +
    'exec 9<<<"$startup"; exec "$BASH" --rcfile /dev/fd/9 -i';
  const launcher = [
    'case "${SHELL-}" in',
    '*/bash) if [ -x "$SHELL" ] && [ -d /dev/fd ] && command -v base64 >/dev/null 2>&1;',
    'then exec "$SHELL" -c ' + quote(bashStart) + '; fi ;;',
    ...(marked ? ['*/zsh) if command -v base64 >/dev/null 2>&1; then ' + zshLauncher(promptToken, fallback) + '; fi ;;'] : []),
    marked ? '*) : ;;' : '*/sh|*/dash|*/ksh|*/zsh|*/fish|*/csh|*/tcsh) printf "%s\\n" "RySSH 已打开普通 SSH 会话。中文查询需要 Bash。" ;;',
    'esac;',
    fallback,
  ].join(' ');
  return 'sh -c ' + quote(launcher);
}
