# Agent / developer reference

This file is for anyone (human or agent) making code changes. End-user install
and usage live in `README.md`; the architecture overview lives here, with the
detailed rationale for each state-machine decision in
[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — read it before touching
state-transition logic in `tab-title.sh` or `sweep-bell-state.sh`.

## Contents

- [Session start](#session-start)
- [Post-change checklist](#post-change-checklist)
- [Architecture](#architecture)
  - [Why state files instead of AppleScript tab enumeration](#why-state-files-instead-of-applescript-tab-enumeration)
  - [Why `refreshallplugins` vs `refreshplugin?name=…`](#why-refreshallplugins-vs-refreshpluginname)
- [Scripts](#scripts)
- [Environment variables](#environment-variables)
- [Validator](#validator)
- [Picking SF Symbols](#picking-sf-symbols)
- [Gotchas](#gotchas)
- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — watching state,
  agents-running state (and stopped-agent records and workflow runs),
  pending-input set, deferred completion notification, refresh gating,
  event log dedup (and
  event timestamp ordering), stale-state cleanup (and the sweep lock), and
  the dashboard's fleet-idle north-star metric

## Session start

**Read `~/.claude/.ccg/changelog.md` before doing any work in this repo.**
The `SessionStart` hook (`.claude/hooks/fetch-changelog.sh`) fetches the Claude Code
changelog and caches it there (12 h TTL). Use the `Read` tool to load it into
context. Missing a changelog entry has caused real debugging time (e.g.
`terminalSequence` was in the 2.1.141 notes but unknown until we hit the
problem). This hook lives in `.claude/settings.json` (project-scoped,
untracked) — absent from both the root `settings.json` and
`~/.claude/settings.json` so it fires only for sessions in this repo.

## Post-change checklist

After every change, verify the following in order:

1. **Validator** — run `./tests/validate.sh`. It must pass. If the change
   introduces new behavior, extend the validator to cover it before considering
   the change complete.
2. **Tab title verification** — to confirm a title change took effect in a
   live session, use one of: `tail ~/.claude/.ccg/termseq.log` (every
   `tab-title.sh` run appends a timestamped line with the exact title and
   session id), or osascript to read Ghostty's current tab titles. Do not
   rely on the user manually confirming.
3. **Tab targeting** — will notifications still focus the correct tab?
   `focus-ghostty-tab.sh` uses contains-match against Ghostty tab titles; confirm
   the title stored in state files and passed via `terminal-notifier` still
   uniquely identifies the session.
4. **Notification text** — does any user-visible string need updating?
5. **README.md** — does the human-facing documentation still reflect the
   current install flow? (Architecture details don't belong there.)
6. **Dashboard** — open `.ccg/dashboard.html` and inspect every place that
   enumerates session states (the `STATES` constant, the per-state totals
   in `compute()`, the busy/parked split in `fleetSegments`,
   the header's right-now pills, the "Time by state" cards, the 24h
   fleet-activity datasets, the `render()` block). If the change adds
   or renames a state, every one of those must be updated; if it adds a
   new metric, decide whether the dashboard should surface it. **For
   any dashboard change, always (a) deploy the updated file to
   `~/.claude/.ccg/dashboard.html` — don't ask, this overrides item 7 —
   then (b) view it through the running server via the
   `chrome-devtools` MCP, list console messages, and take a snapshot or
   screenshot. Treat any console error, network failure, or visibly
   broken section as a blocking issue and fix it before moving on.**
   The point is to surface render bugs (missing canvases, undefined
   refs, mis-sized charts) before the user sees them, not just to
   confirm the file parses.
7. **Hook parity** — `settings.json` (project) and `~/.claude/settings.json`
   (global) must define the same core hook events (`SessionStart`,
   `Notification`, `UserPromptSubmit`, `PostToolUse`, `Stop`, `StopFailure`,
   `SessionEnd`) with identical matchers and commands. The global file may have
   additional hooks (`PreToolUse`/unfence, `SubagentStop`/agent-arena,
   `Stop`/sync-permissions) that are intentionally absent from the project
   file. **Project-specific hooks go in `.claude/settings.json`** (not in the
   root `settings.json`, which is the source for the deployed global config;
   not in `~/.claude/settings.json`). Their scripts live in `.claude/hooks/`,
   not in `hooks/`. Any change to a shared hook must be applied to **both** the
   root `settings.json` and `~/.claude/settings.json`.
8. **Local deploy** — ask the user whether the change should be copied to
   `~/.claude/hooks/` / `~/swiftbar/` / `~/.claude/.ccg/`.
9. **Commit and push** — every change ends with a commit and a push to
   *all* configured remotes (this overrides the default "only commit
   when explicitly asked" rule for this repo). Remotes to push to are
   whatever `git remote` lists; today that's `origin` and `trilogy`.
   Push to each one in sequence.
   **Always hold the commit and push until the new feature or fix is
   proven working** — not just for bug fixes but for any new behavior.
   "Proven" means the user has confirmed it behaves correctly in
   practice (or there is concrete in-situ evidence it does), NOT merely
   that the validator passes or the code looks right. The validator and
   local diagnostics are necessary but not sufficient. Deploy to
   `~/.claude/...` so the change can be exercised live, then wait. Once
   the user confirms it's working, commit and push immediately without
   asking.

## Architecture

Four layers cooperate:

1. **Tab title (ANSI)** — `tab-title.sh` writes `⏳ Claude Code | …`,
   `🔔 Claude Code | …`, `👀 Claude Code | …` (idle session with a live
   Claude-owned monitor — see "Watching state" below), `☕️ Claude Code | …`
   (idle session with a live background Agent/Task/Workflow — see
   "Agents-running state" below), or the base title (no prefix) via
   `\033]2;<title>\007`. Primary user-visible signal. The menubar plugin
   uses the `binoculars` and `cup.and.heat.waves.fill` SF Symbols for the watching
   and agents-running states respectively (SF Symbols render better than
   emojis at menubar height); the tab title keeps the emoji prefixes
   because terminal ANSI titles render emojis reliably across UIs but
   can't reference SF Symbols.
2. **State files** — `tab-title.sh` also maintains one file per bell-state
   session at `~/.claude/bell-state/<session_id>`. The SwiftBar plugin
   reads this directory as its source of truth. Format:
   - Line 1: full tab title with icon prefix
   - Line 2: status string (`input` | `working` | `watching` | `idle`)
   - Line 3: the claude ancestor PID (stored for all write states).
     `sweep-bell-state.sh` uses it to prune orphaned files when the
     process has exited. The plugin also uses it for `watching` files
     to verify the monitored process is still alive on each poll.
3. **Push refresh** — on actual state transitions, `refresh-menubar.sh` fires
   `open -g swiftbar://refreshallplugins` so SwiftBar re-runs the plugin
   within a few hundred ms. The plugin's filename-encoded 30 s poll is a
   safety net, not the primary path.
4. **Event log + dashboard** — `tab-title.sh` also appends every transition
   to `~/.claude/.ccg/events.jsonl` (append-only JSONL: `{ts, session_id,
   state, title, cwd}`). The single-file dashboard at `~/.claude/.ccg/dashboard.html`
   fetches the log over HTTP every second and computes live + last-24h
   metrics. This layer is independent of bell mode — events are logged
   even when `notifs` mode suppresses bell-state writes for working/idle.

### Why state files instead of AppleScript tab enumeration

The macOS Accessibility API has a **30–60 second lag** reflecting ANSI-set tab
titles while Ghostty is backgrounded. An AppleScript-enumerating plugin made
the menubar feel 30 s+ behind reality. State files are visible to the plugin
within milliseconds, so the menubar updates in ~200 ms of a bell transition.
Diagnosed empirically via `BELL_TRACE` (see `/tmp/bell-trace.log` patterns
like `title-set` at T+0 but AppleScript `lines=0 bytes=0` at T+0, T+30s;
finally `lines=1` at T+60s).

### Why `refreshallplugins` vs `refreshplugin?name=…`

The plugin filename encodes its poll interval (`.30s.sh`), and users may
rename it (e.g. `.1m.sh`). `refreshallplugins` is resilient to that. The
externality (other SwiftBar plugins re-run) is negligible because we only
trigger on bell transitions — typically a few times a minute at most.

The rest of the state machine — watching state, agents-running state (and
the stopped-agent records that make a `SubagentStop` exclusion stick), the
pending-input set (and pre-bell state restore), the deferred completion
notification, refresh gating, event log dedup (and per-session monotonic
event timestamps), stale-state cleanup (and its dashboard-convergence,
sweep-lock and straggler-guard subtleties), the plugin's
` | ` → ` — ` display swap, and the dashboard's fleet-idle north-star
metric — is documented with full decision/why/rejected-alternative
rationale in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md). Read it before
changing any of `tab-title.sh`'s state-upgrade logic, `sweep-bell-state.sh`'s
reconciliation passes, `notify.sh`'s gating, or `dashboard.html`'s metrics.

## Scripts

`hooks/` contains scripts that are **installed globally** (`~/.claude/hooks/`).
`.claude/hooks/` contains scripts that are **project-local** (used only when
Claude runs in this repo, referenced from `.claude/settings.json`).

| Script | Purpose | Triggered by |
|--------|---------|--------------|
| `hooks/tab-title.sh` | Sets the terminal tab title via `terminalSequence` JSON output (Claude Code 2.1.141+) with a direct `/dev/tty` write as fallback; writes/removes `~/.claude/bell-state/<session_id>`; upgrades idle to `watching`/`agents` when a live monitor or background Agent/Task/Workflow is detected (a Workflow counts per run: run dir under `subagents/workflows/wf_<runId>/` present, result file `workflows/wf_<runId>.json` not yet written); on a subagent's `SubagentStop` writes a stopped-agent record (`~/.claude/.ccg/stopped/<sid>/<agent_id>`) so every live-agent counter skips its still-fresh transcript until it resumes; appends real state transitions to `~/.claude/.ccg/events.jsonl` with a sub-second ts clamped above the session's last logged ts (logical-state line 3); arms the deferred "Background task completed" notification (`bg-notify.sh`) on a logical `agents → idle` or `watching → idle` edge (except on `Stop`/`StopFailure`, whose own `notify.sh` covers it) and drops its marker on `end`; fires `refresh-menubar.sh` on actual state change | `SessionStart`, `UserPromptSubmit`, `PostToolUse`, `Stop`, `SubagentStop`, `notify.sh` (for `input`) |
| `hooks/notify.sh` | Sends `terminal-notifier`; skips only the send (never the tab-title/state update) when Ghostty is frontmost with that session's tab selected; on a send or a focus skip, clears the session's deferred Background-ping marker; routes to `tab-title.sh` for title updates; optional `gate=agents` 5th arg suppresses the notification while `_resolve_idle_refinement` is not `idle` — a live background Agent/Task/Workflow subagent or in-flight Workflow run (stopped-agent records don't count as live), a live Claude-owned monitor, or a live cron marker — re-derived from live signals since `tab-title.sh` runs in parallel on `Stop` | `PermissionRequest`, `Stop`, `StopFailure`, `bg-notify.sh` (deferred completion) |
| `hooks/bg-notify.sh` | Deferred "Background task completed": `arm <sid> <edge_ts> [cwd]` writes a per-session marker with a fresh token (`~/.claude/.ccg/bgnotify/<sid>`) and spawns a fully detached checker; after `CCG_BG_NOTIFY_DELAY_SEC` the checker sends via `notify.sh` only if its token is still current (no newer edge, no other notification sent for the session) and the logical state is still `idle` with the edge's ts | `tab-title.sh` / `sweep-bell-state.sh` on the `agents → idle` or `watching → idle` edge |
| `hooks/focus-ghostty-tab.sh` | AppleScript to focus a Ghostty tab by title-contains match; works across windows and single-tab windows | Notification `-execute`, SwiftBar dropdown |
| `hooks/refresh-menubar.sh` | `open -g swiftbar://refreshallplugins`; silent no-op if SwiftBar isn't installed | `tab-title.sh` on state change; `sweep-bell-state.sh` after pruning |
| `hooks/sweep-bell-state.sh` | Prunes bell-state files (dead PID, or >12 h); reconciles dead-but-unended sessions into `events.jsonl` via synthetic `end` events so the dashboard matches the menubar; corrects drifted `agents`/`watching`/`idle` states (honoring stopped-agent records), stamping corrections at append time and clamped above the session's last logged ts; arms the deferred "Background task completed" notification via `bg-notify.sh` on the `agents → idle` or `watching → idle` logical-state edge (a monitor/cron that ended without waking Claude fires no hook), and drops markers on synthetic `end` / after 12 h; single-flight via an `mkdir` lock (`~/.claude/.ccg/sweep.lock`, stale-lock breaking); appends Homebrew to SwiftBar's minimal PATH | Background job dispatched by the SwiftBar plugin after each run |
| `.claude/hooks/fetch-changelog.sh` | Fetches `https://code.claude.com/docs/en/changelog`, strips HTML via `textutil`, caches to `~/.claude/.ccg/changelog.md` (12 h TTL) | `SessionStart` (project-only, via `.claude/settings.json`) |
| `hooks/dashboard-server.sh` | Manages the metrics-dashboard HTTP server (`start`/`stop`/`status`/`toggle`); writes `~/.claude/.ccg/server.pid` and opens browser on start | SwiftBar dropdown entry click |
| `swiftbar/ghostty-bells.30s.sh` | Reads state dir, emits dropdown (sessions + dashboard entry), dispatches sweep in background | SwiftBar 30 s poll + push-refresh URL |
| `.ccg/dashboard.html` | Single-file metrics dashboard; fetches `events.jsonl` over HTTP every second | Served via `python3 -m http.server` from `~/.claude/.ccg/` |
| `.ccg/config.json` | Mode config (`{"mode":"notifs|off|always-on"}`); shipped with `always-on`. Also `fleetBreakMin` (minutes, default 10): gaps between busy stretches longer than this count as breaks, not fleet-idle time. Also `idleHotkeyMods` (default `"ctrl+opt"`; `false`/`""` disables): modifier prefix for the per-row idle-focus hotkeys — the plugin appends SwiftBar `shortcut=<mods>+N` (1…9, then 0) to the first 10 Idle rows | Read by `tab-title.sh` and the SwiftBar plugin; the dashboard re-reads `fleetBreakMin` every tick |
| `hooks/lib/live-state.sh` | Live-state helpers sourced by `tab-title.sh`, `sweep-bell-state.sh`, `notify.sh` and the plugin: `_find_claude_pid` (ancestor walk, `CCG_CLAUDE_PID` override); counters for monitors, agents, workflows and cron markers; stopped-agent records; `_resolve_idle_refinement` (agents > watching > idle). Installed to `~/.claude/hooks/lib/`. Edit here, not in the callers. | Sourced |
| `tests/validate.sh` | End-to-end validator; see below | Manual / CI |

## Environment variables

- **`BELL_TRACE=1`** — enables timestamped tracing in every script on the
  chain. Zero overhead when unset (each `__trace` function early-returns on
  the first line). Enable for a whole session by adding `"BELL_TRACE": "1"`
  under `env` in `~/.claude/settings.json`; for a one-off invocation, prefix
  the command: `BELL_TRACE=1 ~/.claude/hooks/tab-title.sh idle <session_id>`.
- **`BELL_TRACE_LOG`** — override the trace log path (default
  `/tmp/bell-trace.log`). The validator uses this to sandbox.
- **`BELL_STATE_DIR`** — override the state directory (default
  `~/.claude/bell-state`). The validator uses this to sandbox; production
  hooks don't set it.
- **`BELL_CONFIG`** — override the config-file path (default
  `~/.claude/.ccg/config.json`). The validator uses this to sandbox.
- **`CCG_EVENT_LOG`** — override the dashboard event log path (default
  `~/.claude/.ccg/events.jsonl`). The validator uses this to sandbox.
- **`CCG_SESSION_STATE_DIR`** — override the per-session logical-state
  directory used for event-log dedup (default `~/.claude/.ccg/sessions`).
  The validator uses this to sandbox.
- **`CCG_PENDING_DIR`** — override the pending-input set directory (default
  `~/.claude/.ccg/pending`). One subdir per session, one file per actor with
  an unanswered permission request; see "Pending-input set" above. The
  validator and `sweep-bell-state.sh` both honor it.
- **`CCG_NO_PID_STALE_MIN`** — staleness cap in minutes (default `30`) for
  state files that carry no claude PID, used by `sweep-bell-state.sh` for both
  the bell-state PID-liveness pass and the logical-state reconciliation no-PID
  fallback. A no-PID file untouched longer than this is reaped (menubar) /
  synthetically ended (dashboard). See "Stale-state cleanup".
- **`CCG_CLAUDE_PID`** — short-circuit the watching-detection walk in
  `tab-title.sh` and `notify.sh`'s `gate=agents`. When set, `_find_claude_pid` returns this value
  immediately instead of walking up from `$PPID` looking for a `claude`
  ancestor. The validator sets it to `999999` (a dead PID) globally so
  no test accidentally walks up to the real claude process the validator
  is running under, and overrides it per-test in the watching section.
  Not used in production hook invocations.
- **`CCG_NOTIF_EXPIRY_HOURS`** — how many hours before a `ccg-*` macOS
  notification is auto-removed by `sweep-bell-state.sh` (default `12`). Set to
  `0` to disable expiry entirely.
- **`CCG_DIR`** — override the dashboard-server's working directory
  (default `~/.claude/.ccg`). Determines where the PID file and server
  log live, and the directory `python3 -m http.server` serves.
- **`CCG_DASHBOARD_PORT`** — override the dashboard server port (default
  `8765`).
- **`GHOSTTY_HOOKS_DIR`** — override the hooks directory path used by the
  SwiftBar plugin (default `~/.claude/hooks`).
- **`CCG_PROJECTS_DIR`** — override the Claude Code projects directory
  searched for subagent transcripts (default `~/.claude/projects`), used by
  `_count_live_agents` in both `tab-title.sh` and the SwiftBar plugin to
  detect background Agent/Task/Workflow liveness. The validator uses this to
  sandbox; production hooks don't set it.
- **`CCG_AGENTS_FRESH_SEC`** — freshness window in seconds (default `60`) for
  a background-agent transcript's mtime before `_count_live_agents` no longer
  counts it as live. See "Agents-running state".
- **`CCG_MONITOR_MIN_AGE_SEC`** — minimum age in seconds (default `5`) for a
  marker-less session-leader child of claude (e.g. an `exec`-launched Monitor)
  to count as a live monitor in `_count_live_monitors`. See "Marker-less
  monitors" in `docs/ARCHITECTURE.md`.
- **`CCG_MONITOR_MAX_AGE_SEC`** — maximum age in seconds (default `14400`,
  `0` = no cap) for a `/tmp/claude-<hex>-cwd` marker child of claude to count
  as a live monitor; older ones are treated as hung leftovers.
- **`CCG_WORKFLOW_STALE_SEC`** — orphan cap in seconds (default `1800`) for
  a Workflow run with no result file: a run dir with no file touched for
  this long is not counted live by `_count_live_workflows` (claude died
  mid-run). See "Workflow runs" in `docs/ARCHITECTURE.md`.
- **`CCG_CRONS_DIR`** — override the cron-job marker directory (default
  `~/.claude/.ccg/crons`). One subdir per session, one file per recurring
  `CronCreate` job (line 1 = claude PID, line 2 = expiry epoch). See "Cron
  jobs" in `docs/ARCHITECTURE.md`.
- **`CCG_STOPPED_DIR`** — override the stopped-agent record directory
  (default `~/.claude/.ccg/stopped`). One subdir per session, one file per
  subagent whose `SubagentStop` fired (line 1 = transcript mtime via
  `stat -f %Fm`, line 2 = transcript path). Honored by all four live-agent
  counters (`tab-title.sh`, `sweep-bell-state.sh`, `notify.sh`'s agents gate,
  the SwiftBar plugin). The validator sandboxes it. See "Stopped-agent
  records" in `docs/ARCHITECTURE.md`.
- **`CCG_BG_NOTIFY_DELAY_SEC`** — how long (default `30`) `bg-notify.sh`
  waits after an `agents → idle` or `watching → idle` edge before sending "Background task
  completed". The validator sets it to `1`. See "Deferred completion
  notification" in `docs/ARCHITECTURE.md`.
- **`CCG_BG_NOTIFY_DIR`** — override the deferred-ping marker directory
  (default `~/.claude/.ccg/bgnotify`). One file per session (line 1 =
  token, line 2 = edge ts, line 3 = cwd). Written by `bg-notify.sh`, cleared
  by `notify.sh` on any send or focus skip, by `end`/synthetic `end`, and by
  the sweep's 12 h hard-age pass. The validator sandboxes it.
- **`CCG_SWEEP_LOCK`** — override the sweep's single-flight lock directory
  (default `$(dirname "$CCG_SESSION_STATE_DIR")/sweep.lock`, i.e.
  `~/.claude/.ccg/sweep.lock`; the default already follows the validator's
  `CCG_SESSION_STATE_DIR` sandbox).
- **`CCG_SWEEP_LOCK_WAIT`** — seconds a sweep waits for a live, fresh lock
  before giving up (default `10`). Locks with a dead owner PID or older than
  60 s are broken regardless. The validator shortens it for the
  lock-respected check.

## Validator

`tests/validate.sh` covers: prerequisites, state-file lifecycle,
title-write to parent's TTY (regression guard against the no-controlling-
terminal hook environment introduced in Claude Code 2.1.139), refresh
gating (fire vs skip), event-log dedup + JSON shape, `refresh-menubar.sh`
gate paths, plugin output (SF Symbol + count, bell → idle → working
header and section order, param1 preservation,
` | ` → ` — ` swap, empty-dir hiding, idle-row hotkeys — `shortcut=ctrl+opt+1…9,0` on the first 10 Idle rows in display order including demoted watching rows, none past the 10th or on other sections, `idleHotkeyMods` override and `false`/`""` disable), dashboard-entry toggle (open/stop
based on PID file, stale-PID handling, position after sessions),
`dashboard-server.sh status` modes, stale-file sweep (hard-age prune
at 12 h, fresh files protected, PID-liveness prune for orphaned sessions,
fresh no-PID files kept but stale ones reaped past `NO_PID_STALE_MIN`,
refresh-after-prune), logical-state
reconciliation (a dead-PID session gets a synthetic `end` appended to
`events.jsonl` and its logical-state file removed; a live-PID session is
untouched; the synthetic `end` ts is the trailing-span cap `mtime + 30min`,
not `now`; stale no-PID files reaped past `NO_PID_STALE_MIN`; `tab-title.sh`
writes a 3-line state+pid+last-ts logical-state file, dedup still keys off
line 1, and a legacy 2-line file still dedups and is upgraded on the next
transition),
watching state
(3-line state-file shape with claude PID on line 3 for all write states,
event log records `watching`, notifs mode suppresses the state file,
plugin downgrades stale watching files to idle, `Watching` section
ordered after `Idle` and `Working`), agents-running state (☕️ prefix on
the state file, event log records `agents`, notifs mode suppresses the
state file, precedence over `watching` when both a fresh subagent
transcript and a live monitor marker are present, plugin downgrades a
stale-transcript agents file to idle, `Agents running` section ordered
between `Working` and `Watching`, the finishing agent's own
`SubagentStop` re-derives live state instead of sticking on the stale
logical-state value, and that re-derive excludes the finishing agent's OWN
transcript — which is still mtime-fresh at that exact instant — from the
liveness count, while a genuinely live sibling transcript still keeps the
state at `agents`), `BELL_TRACE` toggle (off = 0
bytes, on = populated), dashboard verdict logic (slices `verdictFor` from
`dashboard.html` by its `// <verdictFor>` markers and runs it under Node
across every branch + precedence boundary — the fixed 50% idle floor, the
±2pt band around your typical day, relative-beats-absolute cases, and the
absolute fallbacks with no baseline; asserts `renderVerdict` has a
`case` for each kind), dashboard fleet metrics (slices the
`// <fleetMetrics>` block and checks on a synthetic fleet that only gaps
from 1 min up to the break threshold count as fleet-idle — sub-minute noise
and breaks don't — plus window clipping, the active/busy gates,
fractional per-bin averages, the fit-to-data percent axis, the 24h
timeline's leading-gap trim, and `breakSecFrom`'s `fleetBreakMin` parsing
(default 10 min; strings, negatives and sub-1-min values fall back)), dashboard straggler handling (slices
`stripStragglers` by its `// <stripStragglers>` markers and runs it under
Node: `end` is terminal so a post-`end` straggler or a tie-colliding synthetic
`end` reads as ended, while a fresh `idle` reopens a resumed session; asserts
both per-session loops route through it), stray-working guard
(a stray `working` — subagent arriving after `idle`, or `__main__` arriving
after `end` deleted the logical-state file — must not resurrect `working`;
the main agent's start-of-turn `working` and a real mid-turn subagent `working`
both still pass through), pre-bell state restore (a bell that interrupts
`agents`/`watching` restores that refinement — re-derived live — instead of
defaulting to `working`; a second concurrent bell does not clobber the first
bell's snapshot; a bell interrupting plain `idle` or genuine mid-turn
`working` still defaults to/stays `working`; the snapshot file is consumed
on restore and cleared on `idle`/`end`), the notify.sh agents-gate (a live
subagent transcript, a live monitor under `CCG_CLAUDE_PID` or a live cron
marker suppresses the `gate=agents` notification entirely; a stale or absent
transcript, or the monitor having exited, lets it through; call sites that
omit `gate` are never suppressed even with a live transcript present), the
deferred completion notification (`sweep-bell-state.sh`'s logical-state
idle-refinement pass arms a `Background task completed` notification on the
`agents → idle` and `watching → idle` edges, and not on `idle → idle`; via
`bg-notify.sh`, both the `tab-title.sh` and sweep edges, from `agents` or
`watching`, send nothing at the edge, write a marker, and send exactly one
ping after `CCG_BG_NOTIFY_DELAY_SEC` if the session stays idle; the hook
returns at once with its stdout captured (checker fully detached); no ping
when a Stop `Task completed` is sent within the delay or the state returns to
`agents`/`watching`/`working`; a `watching → idle` edge logged by the `Stop`
hook arms nothing even when its parallel `notify.sh` sent first, so only
`Task completed` arrives; three flapping edges collapse to one ping; `end`, a
synthetic `end` and the 12 h hard-age pass drop the marker),
the notify.sh focused-tab skip (via a global `osascript` stub driven by
`FAKE_FRONT_APP`/`FAKE_FOCUSED_TAB`: Ghostty frontmost on the session's tab
skips the send but still writes the `input` bell state and clears the
deferred-ping marker; a different selected tab or a non-Ghostty frontmost
app sends), event ts ordering (a sweep
correction appended in the same second as a fractional hook event is the
session's latest state in the dashboard's ts-then-append-order sort, run
under SwiftBar's PATH both with and without a reachable `gdate` — the latter
exercising the `/usr/bin/perl` clock fallback; sweep corrections, synthetic
`end` on the `now` path, and the next `tab-title.sh` event are each clamped
strictly above the session's last logged ts), stopped-agent records (after
agent X's `SubagentStop`, the record is written with X's transcript mtime and
the hook fires `Background task completed` once; Claude Code's post-hook
`SubagentStop` attachment keeps the record; the sweep, the plugin,
`tab-title.sh`'s idle upgrade and `notify.sh`'s agents gate all ignore X's
still-fresh transcript; a live sibling still counts; appending a non-stop
entry to X (a resume) makes every counter count it again and drops the
record, including when only the sweep observes it; `end`, a synthetic `end`,
and the 12 h hard-age cap clean records up), workflow runs (a run whose
agents' transcripts are nested under `subagents/workflows/wf_<runId>/` and
that has no result file upgrades idle to `agents`; a stage agent's
`SubagentStop` mid-run keeps `agents` with no premature completion
notification; the sweep, the plugin and `notify.sh`'s agents gate all count
it; writing the result file settles the sweep to `idle` and fires
`Background task completed` once; a run untouched past
`CCG_WORKFLOW_STALE_SEC` is an orphan, not live), the sweep single-flight lock
(6 concurrent sweeps append a correction exactly once and release the lock;
a dead-owner lock and a >60 s-old lock are broken; a live fresh lock is
respected without removing it), the AskUserQuestion ❓ tab-title
icon (an `input` bell whose payload's `tool_name` is `AskUserQuestion` shows
❓ instead of 🔔 in the tab title while the bell-state file/menubar keep the
plain 🔔 `input` state unconditionally; a plain permission request never
shows ❓; a sibling's plain permission prompt in the same pending set does
not mask a different actor's ❓; the icon reverts to 🔔 once the query
actor's bell clears but a plain sibling is still pending), the sweep's
notification-expiry pass (each `terminal-notifier -remove` gets stdin from
`/dev/null` — otherwise it reads the rest of the `-list ALL` stream as a
message body and *posts* it as a new "Terminal" notification, a
self-sustaining flood — and `ccg-…<TAB><date>` lines inside a message body
are never parsed as groups), and end-to-end `input`→state→plugin latency.

It sandboxes via `BELL_STATE_DIR` pointing at a temp dir, so it never touches
real session state. Global stubs for `terminal-notifier` and for
`open swiftbar://…` keep it from posting real notifications or re-running the
real plugin (and with it the real deployed sweep against live state).

```sh
./tests/validate.sh            # failures + summary
./tests/validate.sh --verbose  # show every passing check
```

Exit code = number of failures. **Every code change must keep this passing,
and any new observable behavior must get a corresponding check.** If you
can't express the new behavior as a validator check, push back on the
change or lean on `BELL_TRACE` to make it observable first.

## Picking SF Symbols

When choosing an SF Symbol for the menubar (the SwiftBar plugin, status
icons, dashboard entries — anything rendered with `sfimage=…` or `:name:`
syntax), DEFAULT to rendering a temporary preview plugin so the user can
see all candidates rendered live in their menubar before deciding. Do not
ask the user to pick from a written list of names — SF Symbols don't read
the same way in prose as they do at menubar size, and the visual will
change the answer.

The temp-plugin pattern:

1. Drop a one-shot plugin into the **actual plugin directory** — the same
   directory the real plugin (`ghostty-bells.30s.sh`) already lives in
   (`~/swiftbar` on this machine; confirm with
   `defaults read com.ameba.SwiftBar PluginDirectory` if unsure — see the
   gotcha below, this is NOT `~/Library/Application Support/SwiftBar/`).
   Name it so it sorts AFTER the real plugin (e.g. `zzz-symbol-demo.5s.sh`)
   so the menubar stays mostly normal.
2. The plugin's title line should put every candidate side-by-side using
   the `:name:` shorthand, e.g.
   `echo "(picking) :eye: :binoculars: :waveform.path.ecg: :eye.circle: | font=.AppleSystemUIFontBold"`.
3. The dropdown should list each candidate with `sfimage=<name>` and a
   short description of when it'd fit, so the user can see each one
   rendered at dropdown size too.
4. Refresh SwiftBar (`open -g swiftbar://refreshallplugins`) and ask the
   user to look at the menubar.
5. AFTER the user picks, remove the demo plugin file (and any transient
   state files you wrote to make a real state visible) and refresh again.

Always offer at least 3–4 candidates including one that's a clear
thematic fit and one that's deliberately different in style (filled vs
outline, abstract vs literal), so the comparison is informative rather
than confirming a single guess.

## Gotchas

- **`/bin/bash` is 3.2.** The deployed scripts run under the kernel's
  interpretation of the `#!/bin/bash` shebang, which is the system bash.
  Avoid features from bash 4+. In particular, apostrophes inside quoted
  heredocs (`<<'EOF'`) confuse bash 3.2 — use `of AppleScript` instead of
  `AppleScript's`.
- **`pgrep -x Ghostty` is unreliable.** Ghostty's comm appears as `ghostty`
  (lowercase) but `pgrep -x` doesn't consistently match it on macOS. Use
  `osascript -e 'tell application "System Events" to return (exists process
  "Ghostty")'` instead.
- **SwiftBar's first-launch picker cannot be skipped.** The `defaults` key
  it actually reads is `PluginDirectory` (with security-scoped bookmark),
  not `PluginDirectoryPath`. Plain `defaults write` doesn't preseed it.
- **The SwiftBar plugin dir is `~/swiftbar`, not
  `~/Library/Application Support/SwiftBar/`.** The latter is SwiftBar's own
  app-support folder (it exists, is writable, and looks plausible) but
  SwiftBar never scans it for plugins — a script dropped there silently
  never appears. Always verify with
  `defaults read com.ameba.SwiftBar PluginDirectory` before writing a demo
  or real plugin file, rather than assuming the path.
- **Hooks can't `open -g` directly during rapid bursts.** All our hook-side
  `open` calls are synchronous (not backgrounded) so we get an exit code
  in trace; SwiftBar's URL-scheme dispatch is fast enough that this adds
  ~50 ms, not meaningful.
- **Tab focus needs Ghostty 1.4+.** `focus-ghostty-tab.sh` finds and selects the
  tab via Ghostty's own AppleScript dictionary (no AX title lag). It activates
  with `open -a` and, unless the tab is already front, waits until System Events
  sees a Ghostty window before `select tab` / `activate window`: raising a window
  mid Space-switch drags it onto the current desktop. The first click may
  trigger a macOS Automation prompt.
