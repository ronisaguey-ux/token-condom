#!/usr/bin/env bash
# token-condom BASH_ENV shim.
#
# Sourced by every non-interactive bash an agent spawns (BASH_ENV=<this file>). It wraps the
# handful of commands whose output is mostly noise, so the compression happens BEFORE the
# model ever sees the bytes — that is the only place it pays: rewriting history instead
# invalidates the provider prefix cache, and a cache miss costs 50x a hit on DeepSeek V4.1.
#
# SAFETY FIRST: if the command line contains a pipe, a redirect or a command substitution,
# the wrapper passes the output through untouched. Compressing inside a pipeline would feed
# mangled text to the next stage and silently break the agent's command.
#
# Kill switch:   TOKEN_CONDOM=0   (per command: prefix the command itself)
# Owner rule:    source, identifiers and prose are never rewritten — only logs, tests, JSON,
#                HTML and repetitive tabular output.

[ "${TOKEN_CONDOM:-1}" = "0" ] && return 0 2>/dev/null || true

# A foreground `sleep` is a full model request spent doing nothing: the agent asked for a
# wait, the tool blocked, and the turn resumed only to look again. Research-fixed 2026-12-08
# with the owner: 2,027 of 15,788 agent requests were `sleep`. Only agent one-liners
# (`bash -c`) are refused, and short waits pass so a retry loop still works.
sleep() {
  local arg="${1:-0}" secs
  secs="${arg%%.*}"
  case "$(tr '\0' ' ' < /proc/$$/cmdline 2>/dev/null)" in
    *" -c "*) : ;;
    *) command sleep "$@"; return $? ;;
  esac
  if [ "${secs:-0}" -gt "${TOKEN_CONDOM_SLEEP_MAX:-3}" ] 2>/dev/null; then
    echo "token-condom: foreground sleep ${arg}s refused — a wait is a whole model request." >&2
    echo "Do the wait in the background and keep working, e.g." >&2
    echo "  nohup sh -c 'sleep ${secs}; <the check>' >/tmp/opencode/wait.log 2>&1 &" >&2
    echo "or check once with a short timeout. Override: TOKEN_CONDOM=0 sleep ${secs}" >&2
    return 1
  fi
  command sleep "$@"
}

# Resolve the binary once. The repo need not live under the agent's $HOME (the original
# box kept the workspace outside it), so try TOKEN_CONDOM_ROOT, the home-based workspace,
# and the PATH entry. TOKEN_CONDOM_ROOT defaults to the original absolute path.
tc_find_bin() {
  local c
  local root="${TOKEN_CONDOM_ROOT:-/home/roni/Roni_workspace}"
  for c in "${TOKEN_CONDOM_BIN:-}" "$root/infra/condoms/token-condom/dist/cli.js" \
           "${HOME:-/root}/Roni_workspace/infra/condoms/token-condom/dist/cli.js" \
           "${HOME:-/root}/.local/bin/token-condom"; do
    [ -n "$c" ] && [ -f "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# ─── global interception ────────────────────────────────────────────────────────
# Per-command wrappers (git/find/ls/pytest/...) fixed the tools someone thought of. This
# re-exec makes it universal: every non-interactive `bash -c` an agent runs becomes
# `token-condom wrap -- bash -c <command>`, so whatever prints — including tools nobody
# wrapped — is compressed by detect() and logged with before/after bytes.
#
# Three things are deliberately left alone, because filtering them either breaks them or
# costs more than it saves:
#   * interactive shells (stdout is a tty) and anything using a tty
#   * commands that stream forever or paint a screen (tail -f, watch, top, ssh, tmux, ffmpeg)
#   * TOKEN_CONDOM=0, and shells already inside the wrapper (TC_WRAPPED).
# A bypass is logged too, so the list can be tuned from evidence.

# Attribution: the tmux pane name is the agent name, and every pane is launched with it.
# Fall back to the pane's session so a hand-started shell still logs honestly.
tc_agent() {
  if [ -n "${AGENT_NAME:-}" ]; then printf '%s' "$AGENT_NAME"; return 0; fi
  if [ -n "${TMUX:-}" ]; then
    local n
    n=$(tmux display-message -p '#S' 2>/dev/null) && [ -n "$n" ] && { printf '%s' "$n"; return 0; }
  fi
  printf 'unknown'
}

TC_BIN="$(tc_find_bin || true)"
TC_LOG="${TOKEN_CONDOM_LOG:-/tmp/opencode/token-condom.log}"
tc_log_bypass() {
  local reason="$1"
  if [ -f "$TC_LOG" ] && [ "$(stat -c%s "$TC_LOG" 2>/dev/null || echo 0)" -gt 8388608 ]; then
    mv -f "$TC_LOG" "$TC_LOG.1" 2>/dev/null
  fi
  printf '{"ts":"%s","agent":"%s","cmd":"%s","rc":null,"in_b":0,"out_b":0,"kind":"bypass","ms":0,"bypass":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" "$(tc_agent)" \
    "$(printf '%s' "$BASH_EXECUTION_STRING" | head -c 200 | tr '\n\r"\\' '    ')" "$reason" \
    >> "$TC_LOG" 2>/dev/null
}


# Judge an ssh remote command by its COMMAND POSITIONS, not substrings. The old case
# patterns treated any " top" inside "stop" as the top pager, and any "tmux ls" as an
# interactive session (2026-12-26 log pass: systemctl --user stop and 11 read-only tmux
# commands were bypassed and never compressed). Returns 0 (bypass) or 1 (safe to wrap).
tc_rcmd_bypass() {
  local rcmd="$1" seg t w sub args j n
  local -a all=() tok=()
  case "$rcmd" in *"nohup "*"&"*) return 0 ;; esac
  local IFS=$';\n|&'
  read -ra all <<< "$rcmd"
  IFS=$' \t\n'
  for seg in "${all[@]}"; do
    tok=()
    read -ra tok <<< "$seg"
    n=${#tok[@]}
    [ "$n" -gt 0 ] || continue
    j=0
    while [ "$j" -lt "$n" ]; do
      t="${tok[$j]}"
      t="${t#(}"; t="${t#\{}"; t="${t#\'}"; t="${t#\"}"; t="${t%\'}"; t="${t%\"}"
      case "$t" in
        ''|*=*) j=$((j+1)) ;;
        sudo|env|nice|nohup|setsid|command|time|exec|stdbuf|ionice) j=$((j+1)) ;;
        timeout)
          j=$((j+1))
          [ "$j" -lt "$n" ] && j=$((j+1)) ;;
        *) break ;;
      esac
    done
    [ "$j" -lt "$n" ] || continue
    w="${tok[$j]#\'}"; w="${w#\"}"; w="${w%\'}"; w="${w%\"}"
    sub="${tok[$((j+1))]:-}"
    sub="${sub#\'}"; sub="${sub#\"}"; sub="${sub%\'}"; sub="${sub%\"}"
    args=" ${tok[*]:$((j+1))} "
    case "$w" in
      tmux)
        case "$sub" in
          capture-pane|list-sessions|ls|list-panes|list-windows|has-session|display-message|show-options|list-buffers|info) : ;;
          *) return 0 ;;
        esac ;;
      tail)
        case "$args" in *" -f "*|*" -f"|*" --follow"*|*" -F "*|*" -F"|*" --pid"*) return 0 ;; esac ;;
      journalctl)
        case "$args" in *" -f "*|*" -f"|*" --follow"*) return 0 ;; esac ;;
      docker|kubectl)
        case "$sub" in logs) return 0 ;; esac ;;
      watch|less|more|screen|top|htop|ffmpeg) return 0 ;;
      bash|sh|zsh|fish|dash|ksh|python|python3|node|irb|sqlite3|mysql|psql)
        # Only a bare interpreter (or an explicit interactive/-s/- stdin read) is a REPL.
        # `python3 --version`, `node script.js`, `python3 -m mod` are one-shot output and
        # must be wrapped: treating every interpreter word as interactive bypassed an
        # `ssh ... uname; python3 --version; ls` probe (2026-12-27 log pass).
        case "$seg" in
          *" -c "*|*"-c "*) : ;;
          *" -e "*|*"-e "*) : ;;
          *"<<"*|*" < "*|*" <"$'\t'*) : ;;
          *)
            local _a="${args#"${args%%[![:space:]]*}"}"
            _a="${_a%"${_a##*[![:space:]]}"}"
            [ -n "$_a" ] || return 0
            case "$args" in *" -i "*|*" -i"|*" --interactive"*) return 0 ;; esac
            case "$sub" in -| -s) return 0 ;; esac ;;
        esac ;;
    esac
  done
  return 1
}

tc_wrap() {
  [ "${TOKEN_CONDOM:-1}" = "0" ] && return 0
  [ "${TC_WRAPPED:-0}" = "1" ] && return 0
  [ -n "${BASH_EXECUTION_STRING:-}" ] || return 0
  if [ -t 0 ] || [ -t 1 ]; then return 0; fi
  command -v node >/dev/null 2>&1 || return 0
  [ -n "${TC_BIN:-}" ] && [ -f "$TC_BIN" ] || return 0

  # A bare substring match is too eager (the word "man" lives in "human", "yes" in "eyes"),
  # so pagers/remotes are recognised by the command's FIRST word and streamers by a flag
  # that cannot mean anything else.
  local first="${BASH_EXECUTION_STRING#"${BASH_EXECUTION_STRING%%[![:space:]]*}"}"
  first="${first%%[[:space:]]*}"
  case "$first" in
    watch|htop|top|less|more|vim|vi|nano|nvim|man|screen|nc|telnet|sudo|su)
      tc_log_bypass "interactive"; return 0 ;;
    tmux)
      # tmux only paints a screen when it attaches or runs a session command;
      # its read-only subcommands (capture-pane, ls, list-panes ...) are one-shot
      # output and were 31 bypasses in two days (2026-12-24 log pass).
      local tmux_toks=()
      read -ra tmux_toks <<< "$BASH_EXECUTION_STRING"
      case "${tmux_toks[1]:-}" in
        capture-pane|list-sessions|ls|list-panes|list-windows|has-session|display-message|show-options|list-buffers|info)
          : ;;
        *) tc_log_bypass "interactive"; return 0 ;;
      esac ;;
    ssh)
      # ssh is one-shot unless it really attaches to something. The remote command
      # is judged as a whole: a tty/forward/background option, no remote command, a
      # remote shell, or a remote command that streams or waits forever stays
      # bypassed; everything else is wrapped. The old short allowlist of first
      # words let 182 calls through in one day (2026-12-17 log pass: mostly
      # `ssh host 'cd x && cargo build'` and pgrep wait loops).
      local s="$BASH_EXECUTION_STRING" toks=() i=1 host_seen=0
      case "$s" in
        *" -t "*|*" -tt "*|*" -tt"*|*" -N"*|*" -L "*|*" -D "*|*" -R "*)
          tc_log_bypass "interactive"; return 0 ;;
      esac
      read -ra toks <<< "$s"
      while [ "$i" -lt "${#toks[@]}" ]; do
        case "${toks[$i]}" in
          --*=*) i=$((i+1)) ;;
          -f) tc_log_bypass "interactive"; return 0 ;;
          -o|-p|-i|-l|-F|-J|-b|-c|-e|-m|-O|-Q|-S|-W|-w) i=$((i+2)) ;;
          -?*) i=$((i+1)) ;;
          *) host_seen=1; i=$((i+1)); break ;;
        esac
      done
      # no host, or the host is the last token = no remote command = an interactive shell
      if [ "$host_seen" -eq 0 ] || [ "$i" -ge "${#toks[@]}" ]; then
        tc_log_bypass "interactive"; return 0
      fi
      # Everything after the host is the remote command line (quotes included).
      local rcmd="${toks[*]:$i}"
      if tc_rcmd_bypass "$rcmd"; then tc_log_bypass "interactive"; return 0; fi
      ;;
    yes)
      tc_log_bypass "endless"; return 0 ;;
  esac
  # Scan only shell text before the first heredoc: a python/bash heredoc whose CODE
  # mentions "tail -f" is one-shot, not a streamer (2026-12-27 log pass: four test
  # scripts were bypassed because the literal sat inside a heredoc).
  local tcscan="$BASH_EXECUTION_STRING"
  case "$tcscan" in *"<<"*) tcscan="${tcscan%%<<*}" ;; esac
  case "$tcscan" in
    *"tail -f "*|*"tail --follow"*|*"journalctl -f"*|*"journalctl --follow"*|*"docker logs"*|*" -it "*|*" -ti "*)
      tc_log_bypass "stream"; return 0 ;;
    # ffmpeg is a one-shot encoder: a `for t in ... ffmpeg ...` listing and a `timeout 15
    # ffmpeg -i x.xwd out.png` conversion were both bypassed as endless (2026-12-27).
    *"cargo watch"*|*" --watch"*|*"npm run dev"*|*"npm start"*|*"pnpm dev"*|*"yarn dev"*|*"bun run dev"*)
      tc_log_bypass "endless"; return 0 ;;
    *"uvicorn "*|*"gunicorn "*|*"http.server"*|*"docker compose up"*|*"docker-compose up"*)
      tc_log_bypass "server"; return 0 ;;
  esac

  # Owner, 2026-12-10: `token-condom expand` must return the FULL original, never re-filtered.
  # Agents search it with rg (a pipe bypasses the wrapper anyway) instead of being handed the lot.
  case "$BASH_EXECUTION_STRING" in
    *"token-condom"*" expand "*|*"cli.js expand "*|*"token-condom"*" x "*|*"cli.js x "*)
      tc_log_bypass "expand"; return 0 ;;
  esac

  export TC_WRAPPED=1
  export AGENT_NAME="$(tc_agent)"
  exec node "$TC_BIN" wrap -- bash -c "$BASH_EXECUTION_STRING"
}

tc_wrap
