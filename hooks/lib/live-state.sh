#!/bin/bash
# Live-state helpers shared by tab-title.sh, sweep-bell-state.sh and notify.sh.
# Source only: nothing runs at load time, and these functions do not trace.

# Sub-second wall clock for events.jsonl ts. Falls back to perl (always on macOS), then whole seconds.
_ccg_now_frac() {
  gdate +%s.%3N 2>/dev/null && return 0
  /usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f\n", time' 2>/dev/null && return 0
  date +%s
}

# Echo ts $1, or $2 + 0.001 when $1 <= $2 (the session's last logged ts), so each session's ts strictly increases.
_ccg_clamp_ts() {
  awk -v t="$1" -v p="$2" 'BEGIN { if (p ~ /^[0-9]+(\.[0-9]+)?$/ && t + 0 <= p + 0) printf "%.3f\n", p + 0.001; else print t }'
}

# Ancestor `claude` PID of the calling hook (walks up from $PPID, max 8 hops). Used for monitor
# detection and stored on line 3 of state files. CCG_CLAUDE_PID overrides the walk (validator).
_find_claude_pid() {
  if [ -n "${CCG_CLAUDE_PID:-}" ]; then
    printf '%s' "$CCG_CLAUDE_PID"
    return 0
  fi
  local p=$PPID c
  for _ in 1 2 3 4 5 6 7 8; do
    [ -n "$p" ] && [ "$p" != "0" ] && [ "$p" != "1" ] || break
    c=$(ps -p "$p" -o comm= 2>/dev/null | tr -d ' ')
    case "$c" in
      claude|*/claude) printf '%s' "$p"; return 0 ;;
    esac
    p=$(ps -p "$p" -o ppid= 2>/dev/null | tr -d ' ')
  done
  return 1
}

# Count live Monitor / run_in_background children of claude PID $1. Their command lines carry the
# `/tmp/claude-<hex>-cwd` marker. Sync Bash calls match too but exit in seconds, so an idle match is a live monitor.
# `exec cmd` drops the marker, so also count session-leader children (stat `s`) older than
# CCG_MONITOR_MIN_AGE_SEC (default 5) whose command isn't a hook, plugin, statusline script or git fsmonitor daemon,
# which claude spawns as session leaders too.
# A marker child older than CCG_MONITOR_MAX_AGE_SEC (default 14400, 0 = no cap) is a hung leftover, not a monitor.
_count_live_monitors() {
  local cpid="$1"
  [ -n "$cpid" ] || { echo 0; return; }
  ps -axo ppid=,stat=,etime=,command= 2>/dev/null \
    | awk -v p="$cpid" -v min="${CCG_MONITOR_MIN_AGE_SEC:-5}" -v max="${CCG_MONITOR_MAX_AGE_SEC:-14400}" '
        function secs(e,  d, a, n, s) {
          d = 0
          if (e ~ /-/) { split(e, a, "-"); d = a[1]; e = a[2] }
          n = split(e, a, ":")
          s = a[n] + a[n-1] * 60
          if (n == 3) s += a[1] * 3600
          return s + d * 86400
        }
        $1 != p { next }
        /\/tmp\/claude-[0-9a-f]+-cwd/ { if (max == 0 || secs($3) <= max) n++; next }
        $2 ~ /s/ && secs($3) >= min && !/\.claude\/(hooks|plugins)\/|statusline|fsmonitor--daemon/ { n++ }
        END { print n+0 }'
}

# Stopped-agent records: $CCG_STOPPED_DIR/<sid>/<agent_id>, written on SubagentStop (_record_agent_stop).
# Line 1 = transcript mtime at the stop; line 2 = transcript path. Returns 0 (stopped, skip it) or 1 (live).
# A fresh mtime alone can't tell "still writing" from "wrote its last byte a second ago", hence the record.
# Resume check: Claude Code appends a SubagentStop hook_success attachment ~1 s after the hook, so the
# mtime changes without a resume. Resumed only if the last line is something else.
_agent_stopped() {
  local sid="$1" f="$2" agent rec cur recm last
  agent=$(basename "$f" .jsonl); agent="${agent#agent-}"
  rec="${CCG_STOPPED_DIR:-$HOME/.claude/.ccg/stopped}/$sid/$agent"
  [ -f "$rec" ] || return 1
  cur=$(stat -f %Fm "$f" 2>/dev/null)
  recm=$(head -n1 "$rec" 2>/dev/null)
  [ "$cur" = "$recm" ] && return 0
  last=$(tail -n1 "$f" 2>/dev/null | jq -r 'if .type == "attachment" and .attachment.hookEvent == "SubagentStop" then "stop" else "live" end' 2>/dev/null)
  case "$last" in
    stop) printf '%s\n%s\n' "$cur" "$f" > "$rec" 2>/dev/null; return 0 ;;
    live) rm -f "$rec" 2>/dev/null; return 1 ;;
    *)    return 0 ;;   # unparseable (mid-write): keep excluded, re-check next time
  esac
}

# Write the stopped-agent record for subagent $2 of session $1.
_record_agent_stop() {
  local sid="$1" agent="$2" f dir
  dir="${CCG_STOPPED_DIR:-$HOME/.claude/.ccg/stopped}/$sid"
  for f in "${CCG_PROJECTS_DIR:-$HOME/.claude/projects}"/*/"$sid"/subagents/agent-"$agent".jsonl; do
    [ -f "$f" ] || continue
    mkdir -p "$dir" 2>/dev/null
    printf '%s\n%s\n' "$(stat -f %Fm "$f" 2>/dev/null)" "$f" > "$dir/$agent" 2>/dev/null
  done
}

# In-flight Workflow runs for session $1: run dir present and <sid>/workflows/wf_<id>.json absent.
# Older than CCG_WORKFLOW_STALE_SEC means an orphan from a dead claude, not a live run.
_count_live_workflows() {
  local sid="$1" stale="${CCG_WORKFLOW_STALE_SEC:-1800}" n=0 d newest now
  now=$(date +%s)
  for d in "${CCG_PROJECTS_DIR:-$HOME/.claude/projects}"/*/"$sid"/subagents/workflows/wf_*; do
    [ -d "$d" ] || continue
    [ -f "${d%/subagents/workflows/*}/workflows/${d##*/}.json" ] && continue
    newest=$(stat -f %m "$d"/* 2>/dev/null | sort -n | tail -n1)
    [ $((now - ${newest:-0})) -le "$stale" ] || continue
    n=$((n + 1))
  done
  echo "$n"
}

# Live background Agent/Task subagents plus in-flight workflows for session $1. A subagent is live
# while its transcript (<projects>/*/<sid>/subagents/agent-<hex>.jsonl) is fresh and has no stopped record.
# Optional $2 excludes one agent by id; used right after its own SubagentStop, while its mtime is still fresh.
_count_live_agents() {
  local sid="$1" exclude="${2:-}" fresh="${CCG_AGENTS_FRESH_SEC:-60}" n=0 f age base
  local now projects_dir
  now=$(date +%s)
  projects_dir="${CCG_PROJECTS_DIR:-$HOME/.claude/projects}"
  for f in "$projects_dir"/*/"$sid"/subagents/*.jsonl; do
    [ -f "$f" ] || continue
    if [ -n "$exclude" ]; then
      base=$(basename "$f" .jsonl)
      [ "$base" = "agent-$exclude" ] && continue
    fi
    age=$((now - $(stat -f %m "$f" 2>/dev/null || echo 0)))
    [ "$age" -le "$fresh" ] || continue
    _agent_stopped "$sid" "$f" && continue
    n=$((n + 1))
  done
  echo "$((n + $(_count_live_workflows "$sid")))"
}

# Session-only CronCreate jobs. One marker per job at $CCG_CRONS_DIR/<sid>/<job>: line 1 is the claude
# PID, line 2 the expiry epoch. CronCreate auto-expires recurring jobs after 7 days and fires no hook,
# so the marker carries its own expiry. Markers whose claude PID is gone (exit, or resume under a new PID) are dead.
_crons_dir() { printf '%s' "${CCG_CRONS_DIR:-$HOME/.claude/.ccg/crons}"; }

# Create the marker for job $3 of session $1 (claude PID $2).
_cron_mark() {
  local sid="$1" cpid="$2" job dir
  job=$(printf '%s' "$3" | tr -cd '0-9a-zA-Z_-')
  [ -n "$job" ] && [ -n "$cpid" ] || return 1
  dir="$(_crons_dir)/$sid"
  mkdir -p "$dir" 2>/dev/null || return 1
  printf '%s\n%s\n' "$cpid" "$(( $(date +%s) + 7 * 86400 ))" > "$dir/$job"
}

# Remove the marker for job $2 of session $1.
_cron_unmark() {
  local sid="$1" job dir
  job=$(printf '%s' "$2" | tr -cd '0-9a-zA-Z_-')
  [ -n "$job" ] || return 0
  dir="$(_crons_dir)/$sid"
  rm -f "$dir/$job" 2>/dev/null
  rmdir "$dir" 2>/dev/null
  return 0
}

# Returns 0 if marker $1 is alive (claude PID running, not expired). Otherwise removes it and returns 1.
_cron_alive() {
  local f="$1" pid exp
  pid=$(sed -n '1p' "$f" 2>/dev/null | tr -d ' ')
  exp=$(sed -n '2p' "$f" 2>/dev/null | tr -d ' ')
  if [[ "$exp" =~ ^[0-9]+$ ]] && [ "$exp" -gt "$(date +%s)" ] && [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  rm -f "$f" 2>/dev/null
  return 1
}

# Live cron-job markers for session $1.
_count_live_crons() {
  local sid="$1" n=0 f
  for f in "$(_crons_dir)/$sid"/*; do
    [ -f "$f" ] || continue
    _cron_alive "$f" && n=$((n + 1))
  done
  echo "$n"
}

# Drop dead or expired markers for every session, and then any empty session dirs.
_prune_crons() {
  local d f
  for d in "$(_crons_dir)"/*; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      [ -f "$f" ] && _cron_alive "$f"
    done
    rmdir "$d" 2>/dev/null
  done
}

# Remove all markers for session $1 (on end).
_clear_crons() {
  rm -rf "$(_crons_dir)/$1" 2>/dev/null
}

# Idle refinement from live signals, echoed as agents | watching | idle.
# agents (background subagent or workflow) > watching (live monitor or cron job) > idle.
# Optional $3 excludes one subagent by id (see _count_live_agents).
_resolve_idle_refinement() {
  local sid="$1" cpid="$2" exclude="${3:-}"
  if [ "$(_count_live_agents "$sid" "$exclude")" -gt 0 ]; then
    printf 'agents'
  elif { [ -n "$cpid" ] && [ "$(_count_live_monitors "$cpid")" -gt 0 ]; } \
       || [ "$(_count_live_crons "$sid")" -gt 0 ]; then
    printf 'watching'
  else
    printf 'idle'
  fi
}
