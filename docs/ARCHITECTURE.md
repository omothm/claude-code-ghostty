# Architecture deep-dive

This document holds the rationale behind the state-machine decisions in
`tab-title.sh`, `sweep-bell-state.sh`, `notify.sh`, and `dashboard.html`.
Read the relevant section before touching state-transition logic in those
files. For the four-layer architecture overview, the Scripts table,
environment variables, and the validator summary, see the root
[`CLAUDE.md`](../CLAUDE.md).

## Contents

- [Watching state](#watching-state)
- [Agents-running state](#agents-running-state)
  - [Stopped-agent records (SubagentStop exclusion that sticks)](#stopped-agent-records-subagentstop-exclusion-that-sticks)
  - [Workflow runs (run-level liveness)](#workflow-runs-run-level-liveness)
- [Pending-input set (parallel-subagent bell hold)](#pending-input-set-parallel-subagent-bell-hold)
  - [Pre-bell state restore](#pre-bell-state-restore)
  - [AskUserQuestion bell (❓ tab-title icon)](#askuserquestion-bell--tab-title-icon)
- [Deferred completion notification (agents-gated Stop notification)](#deferred-completion-notification-agents-gated-stop-notification)
  - [Delayed send (bg-notify.sh)](#delayed-send-bg-notifysh)
  - [Focused-tab skip](#focused-tab-skip)
- [Refresh gating](#refresh-gating)
- [Event log dedup](#event-log-dedup)
  - [Event timestamp ordering](#event-timestamp-ordering)
- [Stale-state cleanup](#stale-state-cleanup)
  - [Logical-state reconciliation (dashboard ↔ menubar convergence)](#logical-state-reconciliation-dashboard--menubar-convergence)
  - [Sweep single-flight lock](#sweep-single-flight-lock)
  - [`end` is terminal until resume — dashboard straggler guard](#end-is-terminal-until-resume--dashboard-straggler-guard)
- [Plugin display swap: ` | ` → ` — `](#plugin-display-swap----)
- [Dashboard north-star metric: "Fleet idle on you"](#dashboard-north-star-metric-fleet-idle-on-you)
- [Bell section metric: "Fleet stalled on bells"](#bell-section-metric-fleet-stalled-on-bells)

## Watching state

**Decision:** A session in `idle` state is upgraded to `watching` when the
`claude` ancestor process still has at least one live child whose command
line contains the `/tmp/claude-<hex>-cwd` marker. That marker is emitted by
Claude Code's bash-tool wrapper, so it's present on synchronous Bash calls,
`Bash(run_in_background: true)` shells, and the `Monitor` tool's
long-running background command. Synchronous calls exit in seconds, so any
match while the session has reported idle is a live Monitor or background
bash — work the user should "keep an eye on."

Detection happens entirely in `tab-title.sh`'s `idle` branch:

1. Walk up from `$PPID` (max 8 hops) looking for a process whose `comm` is
   `claude`. The hook's invocation chain is usually `claude → shell →
   tab-title.sh`, so this lands in 1–2 hops. The `CCG_CLAUDE_PID` env var
   short-circuits the walk (used by the validator to point at a PID it
   owns).
2. Run `ps -axo ppid=,command=` and awk-count immediate children of that
   PID whose command matches `/\/tmp\/claude-[0-9a-f]+-cwd/`.
3. If the count is >0, treat the effective status as `watching` for title,
   state file, and event log.

**Why:** Stale watching is handled in the plugin, not the hook: when the
plugin reads a `watching` state file it `kill -0`s line 3 (the claude PID)
and re-runs the awk count, downgrading to `idle` in memory if either check
fails. This lets a session reflect a monitor that exited *after* `Stop`
fired — there's no hook for that transition, so polling on each plugin run
is the only way the dropdown can stay honest.

**Limitation:** Sub-agent (`Task` tool) monitors are not detected — they're
children of a *sub-agent* claude PID, not the main session's. If you need
to extend this, change `_count_live_monitors` to a transitive descendant
walk. Immediate children covers Monitor and `run_in_background` for the
main session, which is the common case.

**Notifications:** a session that stops into `watching` gets no "Task
completed" (the Stop hook's `gate=agents` also checks monitors and cron
markers), and the `watching → idle` edge arms the deferred 'Background task
completed' ping instead — see [Deferred completion
notification](#deferred-completion-notification-agents-gated-stop-notification).
`_find_claude_pid` lives in `hooks/lib/live-state.sh` so `notify.sh`'s gate
resolves the same PID.

**Cron jobs.** A session with a live `CronCreate` job is also `watching`: the
job runs in-process and spawns no child, so the monitor check can't see it.
`tab-title.sh`'s `PostToolUse` branch writes a marker per recurring job at
`~/.claude/.ccg/crons/<sid>/<job_id>` (override: `CCG_CRONS_DIR`): line 1 is
the claude PID, line 2 an expiry 7 days out, matching `CronCreate`'s
auto-expiry, which fires no hook. `CronDelete` removes the marker; `end`
clears the session's dir. Markers whose PID is dead, or that are expired, are
ignored and pruned, so a session that exited or resumed under a new PID drops
its jobs. One-shot jobs (`recurring: false`) get no marker. The shared
resolver in `hooks/lib/live-state.sh` checks monitors and cron markers, and the
sweep and plugin use it too.

## Agents-running state

**Decision:** A session in `idle` state is upgraded to `agents` when it has
a background `Agent`/`Task` invocation (or a `Workflow` run, which spawns
subagents internally and is counted per run — see [Workflow
runs](#workflow-runs-run-level-liveness)) still running. Precedence is
`agents > watching > idle` — if a session somehow has both (e.g. a
background agent that itself launched a monitored Bash command), `agents`
wins.

**Why:** This is distinct from `watching`: a background agent is *real
progress* delegated by the session, whereas watching is a live monitor
passively observing something else.

Detection cannot use the process-tree approach `watching` uses. Confirmed
empirically: a background Agent/Task/Workflow invocation runs **in-process**
inside the main `claude` binary — it spawns no child OS process, so there is
no PID to `ps`-walk to. The only externally-visible liveness signal is on
disk: Claude Code writes a per-subagent transcript at
`~/.claude/projects/<project>/<session_id>/subagents/agent-<hex>.jsonl`
(paired with an `agent-<hex>.meta.json` written once at spawn). The
`.jsonl`'s mtime advances continuously while the subagent is working and
freezes the moment it finishes — "fresh mtime" plays the same liveness role
here that `kill -0` plays for `watching`.

Detection happens in `tab-title.sh`'s `idle` branch, in `_count_live_agents`:
glob `$CCG_PROJECTS_DIR/*/<session_id>/subagents/*.jsonl` (the project-dir
segment is wildcarded — `session_id` alone is unique across projects) and
count entries whose mtime is within `CCG_AGENTS_FRESH_SEC` (default 60s) of
now. `agents` is checked before `watching` in the `idle` upgrade branch, so
it takes precedence per the ordering above.

Stale agents is handled in the plugin, not the hook, mirroring `watching`:
when the plugin reads an `agents` state file it re-runs `_count_live_agents`
(keyed off the state file's own basename, which is the session_id) and
downgrades to `idle` in memory if the transcript has gone stale — same
rationale as watching's `kill -0` recheck, just filesystem- instead of
PID-based since there's no subagent PID to check.

The `agents` state is a refinement of `idle` like `watching`: it's excluded
from `notifs` mode's state file (only logged to `events.jsonl`), and it's
**busy, not parked**, in the dashboard's fleet-idle and bell-stall metrics — the
opposite of `watching`'s exclusion, since a background agent is genuinely
advancing the work while a monitor is merely observing.

**Rejected alternative (mirror the logical-state file in the stray-working
guard):** The finishing background agent is itself what fires
`SubagentStop` → `working` for that actor (see [Pending-input
set](#pending-input-set-parallel-subagent-bell-hold) for the stray-working
guard this hits). The guard originally mirrored the logical-state file
straight back (`idle|watching|agents) effective_status="$_logical"`), which
is correct for `watching` (a monitor's exit isn't itself a hook event, so
nothing else ever re-checks it) but wrong for `agents` — the finishing
agent's *own* SubagentStop is exactly the moment its transcript goes stale,
yet the guard was reading the stale pre-computed value instead of
re-checking liveness. Observed live: the tab stuck on ☕️ for however long
it took the next unrelated hook (a fresh prompt) to fire.

**Fix:** factor the idle→refinement logic into `_resolve_idle_refinement`
(agents > watching > idle, live-checked) and call it from BOTH the initial
idle-upgrade path and the stray-working guard, so a stray subagent `working`
re-derives current liveness instead of trusting the file. `watching`'s
behavior is unaffected: `_resolve_idle_refinement` still finds the same
live monitor marker either way, since re-deriving is a superset of
mirroring when the underlying signal hasn't changed.

**Rejected alternative (re-derive without excluding the finishing actor):**
Re-checking liveness still read `agents` back in practice (observed live:
the tab stuck on ☕️ for 6+ minutes with zero intervening hooks). Root
cause: `_count_live_agents`'s freshness check (`mtime within
CCG_AGENTS_FRESH_SEC`, default 60s) can't distinguish "still writing" from
"wrote its last byte one second ago" — a subagent's transcript mtime is
only a second or two old at the exact instant its own `SubagentStop` fires,
comfortably inside the 60s window. So the stray-working guard's re-derive
counted the very agent whose termination triggered it as still live, and
re-confirmed `agents`. The state only cleared once that transcript aged
*past* 60s on some later, unrelated hook — matching the reported symptom
exactly.

**Fix:** `_count_live_agents` takes an optional exclude parameter (the
finishing actor's id, matched against the transcript's `agent-<id>.jsonl`
basename), threaded through `_resolve_idle_refinement`'s optional third
argument. The stray-working guard passes `$actor` (the current hook
payload's `agent_id`) so a subagent's own `SubagentStop` provably excludes
its own file from the count rather than relying on mtime staleness that
hasn't happened yet. The initial idle-upgrade call site never passes this
— it has no "this specific one just ended" signal, only "check what's live
right now" — so its behavior is unchanged. A genuinely live sibling
subagent's transcript is untouched by the exclusion (only the
`agent-<id>.jsonl` matching the specific actor is skipped), so the state
correctly stays at `agents` when other background work is still running.

### Stopped-agent records (SubagentStop exclusion that sticks)

**Problem:** the exclude parameter above only lives for the one
`tab-title.sh` invocation that handles the `SubagentStop`. Every *other*
live-agent counter — the sweep's `_sweep_count_live_agents`, the plugin's
`_count_live_agents`, `notify.sh`'s agents gate, and `tab-title.sh`'s own
idle upgrade on a later hook — kept counting the just-stopped agent's
transcript as live for up to `CCG_AGENTS_FRESH_SEC` (60 s). So the hook
wrote `idle`, and the next sweep (≤30 s later) flipped the session straight
back to `agents`: a phantom ☕️ on the tab and menubar for up to a minute,
the "Background task completed" notification delayed by the same minute,
and — combined with the [timestamp bug](#event-timestamp-ordering) — a
dashboard that read the session as idle while the logical-state file said
`agents`. `SubagentStop` fires often: not only when a background agent
finishes, but whenever it merely pauses (hands back, or waits for a
`SendMessage`), and it may resume later.

**Decision:** on a subagent's `SubagentStop` (any branch of the `working`
handler — held bell, pre-bell restore, mid-turn or settled), `tab-title.sh`
writes a per-agent record **before** any liveness re-derive:

```
~/.claude/.ccg/stopped/<session_id>/<agent_id>     (override: CCG_STOPPED_DIR)
  line 1: transcript mtime at that moment (stat -f %Fm, sub-second)
  line 2: transcript path (informational)
```

Every counter skips a fresh transcript whose record says it is stopped
(`_agent_stopped`, duplicated in all four scripts — the plugin lives in
`~/swiftbar` and the validator points its `GHOSTTY_HOOKS_DIR` at an empty
dir, so a shared sourced library was rejected). The record check runs only
for transcripts that already passed the freshness test, so the common path
is one extra `[ -f ]`.

**Resume detection:** a record stops applying once the agent resumes.
Verified empirically on real transcripts: a resumed agent appends to the
*same* `agent-<id>.jsonl` (first a `user` entry, "The coordinator sent a
message while you were working: …", then assistant turns), so its mtime
advances. The check is: mtime unchanged → stopped; mtime changed → look at
the transcript's last line — still a `SubagentStop` hook attachment →
stopped (refresh the recorded mtime); anything else → resumed (delete the
record, count it); unparseable (mid-write) → stay excluded and re-check on
the next call.

**Rejected alternative (any mtime advance = resumed):** Claude Code
appends a `{"type":"attachment","attachment":{"type":"hook_success",
"hookEvent":"SubagentStop"}}` line to the subagent transcript *after* the
`SubagentStop` hooks run — measured ~0.1–0.6 s after the hook's event ts on
real data, and all 296 finished transcripts sampled end with exactly that
line. A pure mtime comparison would therefore read every stop as an
immediate resume and reintroduce the phantom.

**Rejected alternative (age grace: "resumed only if mtime advanced by >N
s"):** works for the attachment write, but the right N depends on how long
the slowest `SubagentStop` hook takes (users may install their own), and a
resume within N seconds of the stop would be missed until a later write.
The last-line check has no tuning knob.

**Cleanup:** records deliberately survive `idle` (a background agent that
stopped while the session idles must stay excluded). `tab-title.sh end`
removes `stopped/<sid>/`; the sweep removes it alongside a synthetic `end`
and hard-expires any `stopped/<sid>/` dir with no record created for 12 h
(mirrors the pending-dir cap — a record only matters while its transcript
is still fresh).

**Corollary — the completion notification moves into the hook:** with the
sweep no longer flipping back to `agents`, it never sees an `agents → idle`
edge for an agent that stopped via `SubagentStop`, so the "Background task
completed" notification would have silently disappeared. `tab-title.sh`
now arms it itself on a logical `agents → idle` transition (see
[Deferred completion notification](#deferred-completion-notification-agents-gated-stop-notification)),
and `notify.sh`'s agents gate honors records so the Stop hook's "Task
completed" isn't swallowed by a stopped-but-fresh transcript.

### Workflow runs (run-level liveness)

**Problem:** a `Workflow`'s agents don't write where plain background
agents do. Their transcripts land one level deeper, at
`<session_id>/subagents/workflows/wf_<runId>/agent-<hex>.jsonl`, next to
the run's `journal.jsonl` (`launched`, then one `started`/`result` pair
per agent). The `subagents/*.jsonl` glob never reached them, so a
session whose only background work was a workflow settled to plain
`idle`. The Stop hook's "Task completed" also went out while the run
was still going. Claude Code's own docs don't give workflows a
separate session status either: agent view's supervisor section says
"a running subagent, workflow, or monitor counts as working".

**Decision:** count workflows **per run**, not per agent transcript. A
run is in flight while its run dir exists and its result file
`<session_id>/workflows/wf_<runId>.json` doesn't. Claude Code writes
that file (`status` = `completed`/`failed`, plus `durationMs`,
`agentCount`, …) only when the run ends. Its birth time equals its
mtime, which equals the run's end time, while the run dir and journal
date from launch (checked on disk across 33 local runs). A dir that
has gone without a result file and with no file touched for
`CCG_WORKFLOW_STALE_SEC` (default 1800 s) is treated as an orphan,
not a live run. That's the case where claude died mid-run and the
session was later resumed with the same id. All four live-agent
counters add `_count_live_workflows` to their per-transcript count, and
`notify.sh`'s agents gate checks it too.

**Why per run:** stage gaps. In a multi-stage workflow (a `pipeline`,
or a `parallel` barrier followed by more agents), there are moments
when no agent is running. The last agent of a stage has fired
`SubagentStop` and the next stage hasn't spawned yet. Per-transcript
counting would read that gap as "all done". It would flip the session
to `idle`, fire "Background task completed" mid-run, and then flip
back to `agents` once the next stage's first transcript appeared. The
result file is the run's own end-of-run signal. On the main side it
coincides with the task-notification turn, and the sweep fires the
deferred notification on that `agents → idle` edge.

**Rejected alternative (extend the per-transcript glob to
`subagents/workflows/wf_*/agent-*.jsonl`):** this is the smallest diff,
but it reproduces the stage-gap false completion above. It would also
make every counter depend on `SubagentStop` stopped-agent records for
workflow agents.
That firing is seen on disk (`hook_success` `SubagentStop` attachments in
workflow transcripts), but the hooks docs don't promise it.

**Rejected alternative (Stop/SubagentStop `background_tasks[]`, `type ==
"workflow"`):** this signal is documented, but it only exists inside
a hook payload. The sweep and the plugin run with no payload, and a
workflow finishing isn't itself a main-session hook event. They'd
still need an on-disk signal, and then the payload would just be a
second source that could disagree with it.

**Rejected alternative (no staleness cap):** an orphaned run (no result
file ever written) would pin the session at ☕️ indefinitely once the
session is resumed. It would also suppress every gated "Task
completed" notification. The cap is generous because the result file,
not mtime, is the authoritative "done" signal. A workflow agent inside
one long tool call writes nothing to its transcript until the call
returns.

## Pending-input set (parallel-subagent bell hold)

**Problem:** Subagents (`Agent`/`Task` tool) share the parent's
`session_id` but fire their own hook events. With multiple subagents
running, one subagent raising a permission prompt (`input`) and another
finishing a tool call (`PostToolUse` → `working`) race over the *single*
per-session state file — last write wins, so `working` clobbers the bell
within seconds and it can never be answered. (This is distinct from the
`watching` case: N subagents running means the **main agent is genuinely
working** — it's blocked awaiting them — whereas a monitors-only session is
parked. The two must not collapse to the same state.)

**Decision:** key a **per-actor pending set** at
`~/.claude/.ccg/pending/<sid>/`, one empty file per actor with an
unanswered permission request:

- The actor key is the hook payload's **`agent_id`** (verified empirically:
  subagent `PostToolUse`/`PermissionRequest` payloads carry `agent_id` +
  `agent_type`; the main agent's carry neither). The main agent maps to the
  `__main__` sentinel — hex `agent_id`s can never collide with it.
  `transcript_path` is **not** usable as the key: it points at the *parent*
  transcript for subagent events too.
- **`input`** → add this actor's file to the set.
- **`working`** → remove *this actor's* file (match-by-id, not "clear any
  one" — a busy sibling must not clear a different actor's bell), then if
  the set is still non-empty, downgrade the effective status back to
  `input` so the bell holds.
- **`idle` / `end`** → clear the whole set (the turn genuinely ended; the
  main `Stop` can't fire while a subagent is still pending).
- Each actor only ever touches its **own** file, so concurrent subagent
  processes never race on shared state — no lock needed.

**Reaper for the no-`PostToolUse` paths:** a **denied** permission never
runs a tool, so no `PostToolUse` ever fires for that actor. `SubagentStop`
is therefore wired (in both `settings.json` files) to `tab-title.sh
working`, which removes the actor via the same match-by-id path. Without it
a denied subagent's bell would stick forever. (`agent_id` arrives two ways:
as **arg 3** on the `input` path — `notify.sh` forwards it — and via
**stdin `.agent_id`** on the `working`/`SubagentStop` path that reads the
raw hook JSON.)

**Rejected alternative (accept the occasional stray `working`):** Wiring
`SubagentStop → working` has a flip side: a stray `working` can arrive
after the session has already settled. Two observed variants:

- **Stray-late-SubagentStop**: a subagent's terminal event lands a second
  or two after the main agent's `Stop` settled to `idle`, with no pending
  bell to clear (observed: `idle` at T, subagent `working` at T+2s, frozen
  ⏳ for 28 min).
- **Stray-main-after-end**: a `Stop`/`StopFailure` hook fires after
  `SessionEnd` already removed the logical-state file. The actor is
  `__main__`, so the old subagent-only guard missed it (observed: `end` at
  T, `__main__` `working` at T+0.66s, no-PID bell-state file, frozen ⏳
  until the 60-min stale cap).

**Fix:** the `working` branch guards against both:

- **Subagent stray (A)**: when a subagent (`actor=<hex>`) arrives with
  empty pending set and logical state already settled (`idle`/`watching`),
  mirror it back to that settled state. Mid-turn subagent working
  (logical=`working`) and the main agent's own working both pass through.
- **Main-after-end stray (B)**: when `__main__` arrives with empty pending
  set and the logical-state file is **absent** (deleted by the prior `end`
  handler), suppress to `idle`. The distinguisher is the absent file: in
  real sessions `SessionStart` always fires `idle` (which creates the file)
  before any `working`, so absent means post-end. The main agent's
  legitimate start-of-turn `working` always arrives while the file exists
  (containing `idle`), so it still passes through.

This is why the logical-state file (`~/.claude/.ccg/sessions/<sid>`) is
read in the pending-set block, not just for event-log dedup.

**Crash cleanup:** a session that dies without firing `idle`/`end` leaks
its pending dir. `sweep-bell-state.sh` hard-expires any pending dir
untouched for 12h (mirrors the state-file cap; tidy-up only, no menubar
refresh). Sandbox via `CCG_PENDING_DIR`.

### Pre-bell state restore

**Problem:** Answering a bell used to unconditionally drop the tab into
`working` once the pending set emptied — correct for the common case (main
agent was mid-turn) but wrong whenever the bell interrupted a *non-working*
idle-family state. The concrete trigger: a backgrounded subagent ([agents
state](#agents-running-state)) raises its own permission prompt. The main
session was never "working" in the ⏳ sense; it was idling on a
still-running background agent. Once that prompt is answered, forcing
`working` painted a wrong tab state until some unrelated later hook
happened to correct it.

**Decision:** snapshot the logical state in force at the **first** bell of
a batch into a flat file, `~/.claude/.ccg/pending/<sid>.prebell` (a sibling
of the `<sid>/` pending-set directory, not inside it — so it survives
independently of which actor files come and go). Rules:

- **`input`, pending set was empty** (first bell in the batch): read the
  current logical-state file and snapshot it to `<sid>.prebell`, unless
  it's already there. A *second*, concurrent bell (a sibling subagent's own
  prompt) must NOT overwrite this — the first bell's snapshot is the one
  true pre-interruption state for the whole batch, and by the time the
  second bell fires the logical state is already `input` (not useful to
  snapshot).
- **`working`, pending set now empty AND a snapshot exists**: consume the
  snapshot (read + delete) and, if it was `watching` or `agents`, re-derive
  that refinement **live** via `_resolve_idle_refinement` rather than
  mirroring the stale value back — same "re-derive not mirror" rationale as
  the stray-working guard, since the snapshotted background agent/monitor
  may have finished during the wait. If the snapshot was plain `idle` (no
  live refinement) or `working`, fall through to the default `working` — a
  bell that interrupted genuinely idle or working state legitimately means
  new work is starting once it's answered.
- **`idle` / `end`**: also remove any leftover `<sid>.prebell`, mirroring
  how the pending-set directory itself is cleared.

**Rejected alternative (exclude the resolving actor's own transcript
here too):** deliberately **not** done, unlike the stray-working guard's
exclude parameter — a subagent whose permission request was just *granted*
usually keeps running, so its transcript is genuinely fresh, and excluding
it would wrongly downgrade `agents` on every granted-permission tool call.
The narrow miss — a *denied* permission causing that subagent to stop
immediately — arrives as a `SubagentStop`, whose [stopped-agent
record](#stopped-agent-records-subagentstop-exclusion-that-sticks) is
written before this re-derive, so that transcript is already excluded.

`sweep-bell-state.sh`'s pending-dir hard-age pass globs `-type d`, which
doesn't match this flat file, so it separately globs `-type f -name
'*.prebell'` to reap one left behind by a crashed session.

### AskUserQuestion bell (❓ tab-title icon)

**Problem:** A plain permission prompt (Bash, Edit, Write, …) needs a single
allow/deny decision. An `AskUserQuestion` tool call fires the *same*
`PermissionRequest` hook event, but it's actually asking the user to pick
from a set of choices — a bell that looks identical to "approve this write"
undersells what's actually being asked.

**Decision:** `notify.sh` inspects the `PermissionRequest` payload's
`tool_name`. When it's exactly `"AskUserQuestion"`, it forwards `kind=query`
as `tab-title.sh`'s 4th argument (`tab-title.sh <status> <session_id>
<agent_id> <kind>`). `tab-title.sh` stores that `kind` as the *content* of
the actor's marker file in the existing per-actor pending-input set (rather
than just an empty sentinel file) and swaps the tab-title icon to ❓ instead
of 🔔 whenever *any* actor currently in the pending set has `kind=query` —
checking the whole set, not just the current actor, so a sibling's ordinary
permission prompt can't mask an AskUserQuestion bell raised by a different
actor in the same session (mirrors the multi-actor reasoning in the
[pending-input set](#pending-input-set-parallel-subagent-bell-hold) above).

**Scope — tab title only:** the bell-state file (what the SwiftBar menubar
reads) and the event log both keep writing the plain `input` state
unconditionally; `kind` is invisible to both. The menubar's 🔔 count and the
dashboard's `input` metric are deliberately unaffected — this is a
cosmetic distinguisher for glancing at the tab bar, not a new logical
state, so it doesn't need a fifth entry in the state machine.

**Menubar-click corollary:** because the bell-state file's icon never
changes, `ghostty-bells.30s.sh` strips the leading `🔔 ` before using the
title as `focus-ghostty-tab.sh`'s contains-match key (both the
notifs-mode dropdown loop and the always-on `input` case) — matching
`notify.sh`'s `match_key`, which was already icon-agnostic. Without the
strip, a menubar click on a session whose live tab title had been swapped
to ❓ would never match, because the live tab title reads `❓ …` while the stale
`param1` string still read `🔔 …`. See [Plugin display swap](#plugin-display-swap---).

## Deferred completion notification (agents-gated Stop notification)

**Problem:** The `Stop` hook's "Task completed" `notify.sh` call fires
whenever the main agent's turn ends — including when a backgrounded
Agent/Task/Workflow subagent is still running (the tab-title `agents`
state), or a Claude-owned monitor or cron job is still live (`watching`).
That's misleading: the main turn paused, but the work isn't actually done,
and notifying at that moment trains the user to check in on
false-positive "done" pings.

**Decision:** `notify.sh` accepts an optional 5th argument, `gate`. When
called with `gate=agents` (the Stop hook's call site: `notify.sh '✅' 'Task
completed' '' '' agents`), it runs `_resolve_idle_refinement` from
`hooks/lib/live-state.sh` — the same resolver `tab-title.sh`, the sweep and
the plugin use — with the claude PID from `_find_claude_pid`, and exits
silently before sending anything unless it returns `idle`. So a fresh
(`CCG_AGENTS_FRESH_SEC`, default 60s) subagent transcript, an in-flight
Workflow run, a live monitor child of the claude PID, or a live cron marker
each suppress it. It re-derives from live signals rather than reading the
logical-state file because Claude Code runs the Stop hook's `tab-title.sh
idle` in parallel, so that file may not be written yet. Other call sites
(`PermissionRequest`, `StopFailure`, and `bg-notify.sh`'s deferred send)
don't pass `gate`, so they're never suppressed.

**Why not suppress outright:** that would create a silent gap: nothing else
was watching for the background work to actually finish. The counterpart
lives in `sweep-bell-state.sh`'s existing logical-state idle-refinement
pass (see [Agents-running state](#agents-running-state)) — the same pass
that already rewrites a session's logical state from `agents` or
`watching` to `idle` once the transcript goes stale or the monitor/cron is
gone also arms `bg-notify.sh` for a 'Background task completed'
notification on those `agents → idle` and `watching → idle` edges (not
`idle → idle` no-ops; see [Delayed send](#delayed-send-bg-notifysh)). For a
monitor or cron that ends without waking Claude, no hook fires at all, so
this pass is the only signal. It already runs every
~30s via the SwiftBar plugin regardless of bell mode, so it's the natural
place to catch "background work just finished" without adding a new
poller. `cwd` for the notification's subtitle is looked up from the most
recent non-empty `cwd` field logged for that session in `events.jsonl`,
since the logical-state file itself carries no cwd.

**Second edge-watcher — `tab-title.sh`:** the common way a background agent
ends is its own `SubagentStop`, which `tab-title.sh` resolves straight to
`idle` (and, via the [stopped-agent
record](#stopped-agent-records-subagentstop-exclusion-that-sticks), keeps
there). The sweep then never observes `agents`, so `tab-title.sh` arms the
same deferred 'Background task completed' itself whenever it logs a
logical `agents → idle` or `watching → idle` transition. The two can't
double-arm: whichever logs `idle` first moves the logical state off
`agents`/`watching`, and the other sees no edge. The sweep remains the
watcher for the no-hook path (the transcript simply ages out, or the
monitor exits quietly). Before this, the notification only arrived
because the sweep wrongly re-counted the stopped agent as live and then saw
it age out ~60 s later. The `notify.sh` agents gate also honors stopped-agent
records — otherwise the Stop hook's "Task completed" would be suppressed by
a stopped-but-fresh transcript while `tab-title.sh` settles to plain `idle`,
and the user would get neither notification.

**No arm on `Stop`/`StopFailure`:** a monitor's exit wakes Claude; if the
woken turn calls no tools, no hook moves the logical state off `watching`,
so that turn's `Stop` is what logs `watching → idle`. Its parallel
`notify.sh` already sends "Task completed" (or the error notification), and
may clear the marker before `tab-title.sh` arms, so an arm there would
double it 30 s later. `tab-title.sh` skips arming when the hook event is
`Stop` or `StopFailure`, for `agents → idle` too.

### Delayed send (bg-notify.sh)

**Problem:** sending the ping on the edge itself double-pinged and flapped.
Measured on `events.jsonl` and transcripts since Oct 20: of 751 `agents →
idle` edges, 231 were followed 5–30 s later by the Stop hook's own "Task
completed" (the last subagent's `SubagentStop` fires the ping mid-turn, the
subagent's message wakes the main agent, and that turn's Stop pings again),
and 226 went `idle → agents` again within 2 s, each edge with its own ping.
In 42% of edges no Stop followed, so the Background ping is often the only
completion signal and must stay.

**Decision:** both edge-watchers call `bg-notify.sh arm <sid> <edge_ts>
[cwd]` instead of `notify.sh`. It writes `~/.claude/.ccg/bgnotify/<sid>`
(override `CCG_BG_NOTIFY_DIR`; line 1 token, line 2 the edge's logical-state
ts, line 3 cwd) via write-then-rename, and spawns `bg-notify.sh fire <sid>
<token>` under `nohup` with stdin/stdout/stderr all redirected, so the hook
returns at once and Claude Code isn't left waiting on its pipes. After
`CCG_BG_NOTIFY_DELAY_SEC` (default 30) the checker sends only if:

1. the marker still holds its token — a newer edge overwrote it (flapping
   collapses to the last edge's checker), or `notify.sh` removed it because
   it sent, or focus-skipped, another notification for the session (the
   Stop hook's "Task completed" supersedes the ping); and
2. the logical-state file still reads `idle` **with the edge's line-3 ts**.

`end`, the sweep's synthetic `end` and its 12 h hard-age pass remove
markers. The "only one watcher sees the edge" property is untouched: arming
happens exactly where the send used to.

**Why the ts check, not just "line 1 is idle":** any transition at all
since the edge (e.g. `idle → working → idle` for a quick turn, or `idle →
agents`) rewrites line 3. Each of those means the user or the main agent has
moved on, and the turn's own Stop covers completion, so a stale ping 30 s
later would be noise. A later `watching → idle` is a new edge and re-arms
with its own ts. It costs nothing extra: line 3 is already
written on every transition.

**Why 30 s:** 231 Stop pings landed 5–30 s after the edge; a shorter delay
would still double-ping most of them. The cost is that a background-only
finish is reported 30 s late.

**Rejected alternative (cancel on the next hook instead of a timer):**
nothing is guaranteed to fire after a quiet background finish (42% of
edges), so the cancel-only shape would need a poller anyway. The sweep runs
every ~30 s but only while SwiftBar is running, and would add up to 30 s of
jitter.

**Rejected alternative (send from the sweep after N s of `idle`):** same
SwiftBar dependency, and the sweep has no record of which idle sessions had
an `agents` edge without the marker anyway.

**Rejected alternative (notify.sh writes a "last sent" stamp the checker
compares against the edge ts):** it covers a send that lands *before* the
arm, which a marker clear cannot. But the Stop hook's `tab-title.sh idle`
and `notify.sh` run in parallel and the race would need slack-tuned
timestamps. The only way Stop itself logs the edge is a tool-less woken turn
(previous state still `watching` or `agents`), and there `tab-title.sh`
simply does not arm (see "No arm on `Stop`/`StopFailure`" above).

### Focused-tab skip

`notify.sh` skips the `terminal-notifier` send when Ghostty is the
frontmost app and its selected tab-bar radio button's name contains the
session's `match_key`. It was removed in 718c304: with fast tab switching,
being on a tab when the bell fired no longer meant you'd see it, and
sessions were left waiting. It is back by user decision, with one fix:
the old version exited before the tab-title update, so an input bell on the
focused tab never set the bell state. Now only the send is skipped; the
tab-title/state update always runs first. A skip counts as "the user saw
it", so it clears the session's deferred-ping marker exactly like a send.
The deferred ping itself goes through `notify.sh`, so it re-checks focus at
send time. The validator stubs `osascript` (`FAKE_FRONT_APP`,
`FAKE_FOCUSED_TAB`) so it never reads the real Ghostty.

## Refresh gating

**Decision:** `tab-title.sh` compares the desired state file against the
on-disk state file and only fires `refresh-menubar.sh` when something
actually changed.

**Why:** `PostToolUse` fires after every tool call and sets status=working;
without gating, every tool use would trigger a plugin refresh. The gate:

- `input`: fire only if file didn't exist or content differs.
- `idle` / `working`: fire only if the file existed and was removed.
- `query`: never fires; read-only path.

## Event log dedup

**Problem:** `events.jsonl` must record real transitions only —
`PostToolUse` fires after every tool call, so a naive append would flood
the log.

**Decision:** `tab-title.sh` keeps a per-session "logical state" file at
`~/.claude/.ccg/sessions/<sid>` and only appends to `events.jsonl` when the
new state differs from that file. The file is three lines: **line 1 the
state name, line 2 the ancestor claude PID** (the same PID stored on line 3
of bell-state files), **line 3 the ts of the last event logged for the
session** (see [Event timestamp ordering](#event-timestamp-ordering)). Line
2 lets `sweep-bell-state.sh` reconcile dead sessions back into the event
log — see [Stale-state cleanup](#stale-state-cleanup). All readers
(`head -n1` dedup here, the stray-subagent guard, the sweep's `sed -n 2p`)
take only the lines they need, so the added lines are transparent to them,
and a legacy 2-line file simply means "no clamp" until the next transition
rewrites it. The sweep writes the same 3-line shape when it logs a
correction. On `end`, the per-session file is removed so a future
`SessionStart` for the same `session_id` would re-emit `idle`. A pure
`end` with no prior state is dropped to avoid zombie entries from stray
hook invocations.

This layer is intentionally independent of bell mode: in `notifs` mode the
bell-state file isn't written for `idle`/`working`, but the event log still
gets every transition. Sandbox via `CCG_EVENT_LOG` and
`CCG_SESSION_STATE_DIR` env vars (the validator does this).

### Event timestamp ordering

**Problem:** the dashboard under-reported `agents` time (~48% of the real
value over 24 h). The dashboard orders events by `ts`, then file-append
order (`parseEvents`). `tab-title.sh` stamps with `gdate +%s.%3N`
(fractional; the hook PATH has Homebrew). But the SwiftBar plugin launches
`sweep-bell-state.sh` with SwiftBar's PATH (`/usr/bin:/bin:/usr/sbin:/sbin`
— no `gdate`), and the sweep's `gdate … || echo "$_now"` silently fell back
to an **integer captured at script start**. Its correction (`agents` at
`…067`) was written *after* a hook's `idle` at `…067.430` yet sorted
*before* it, so the session read as idle. Worse, the logical-state file now
said `agents`, so `tab-title.sh`'s dedup suppressed every later `agents`
event — the session stayed "idle" on the dashboard until it changed state.
(The [stopped-agent records](#stopped-agent-records-subagentstop-exclusion-that-sticks)
fix removed the main source of these same-second corrections; this fixes
the ordering for the corrections that legitimately remain.)

**Decision:**

- **Robust sub-second clock** (`_ccg_now_frac`, in both writers): `gdate`,
  else `/usr/bin/perl -MTime::HiRes=time` (ships with macOS), integer only
  as a last resort. The sweep also appends `/opt/homebrew/bin:/usr/local/bin`
  to its PATH, which additionally makes `terminal-notifier` reachable for
  the deferred notification and notification expiry under SwiftBar.
  *Appended*, not prepended, so a caller's PATH (the validator's stubs) wins.
- **Stamp at append time:** the sweep calls the clock for each event it
  appends, not once at startup — a sweep can run for a second or more while
  hooks keep logging.
- **Per-session monotonic clamp** (`_ccg_clamp_ts`): every appended event,
  from either writer, gets `ts = max(now, last + 0.001)` where `last` is
  logical-state line 3. Write order and ts order then agree for a session
  even across a clock fallback or a clamped predecessor.
- **Re-read before append:** the sweep's correction pass re-reads the
  logical-state file just before appending and skips the session if a hook
  changed it while the sweep was counting transcripts, rather than stacking
  a stale correction on top.
- **Synthetic `end` keeps its trailing-cap semantics:** `min(now, mtime +
  30 min)` is unchanged; the clamp is applied on top but is a no-op on the
  `mtime + 30 min` path (the last ts ≈ mtime, far below the cap). It only
  matters on the `now` path.

**Rejected alternative (fix it in the dashboard):** the two ts values
genuinely differ (`…067` < `…067.430`), so no secondary sort key can
recover the write order; the dashboard can't know which writer's clock to
trust. The writers have to emit sortable timestamps.

**Rejected alternative (read the last ts from `events.jsonl`):** a
`tail`/scan of a 100k-line shared log on every transition (PostToolUse can
fire several times a second) is far more expensive than one extra line in
a file we already read, and the log's last line belongs to *some* session,
not necessarily this one.

## Stale-state cleanup

**Problem:** A session can end without firing `end` — process killed,
Ghostty tab closed mid-prompt, macOS reboot while the SessionEnd hook is
mid-flight. Its state file would otherwise linger as a phantom dropdown
entry.

**Decision:** `sweep-bell-state.sh` handles this with a hard-age pass: any
state file older than 12 h is deleted unconditionally. The graceful path is
the SessionEnd hook calling `tab-title.sh end`, which removes the file the
moment a session exits cleanly; the sweep only matters for crashes and
similar irregular exits.

Faster than the 12 h cap, a **PID-liveness pass** prunes a state file the
moment its owning claude PID (line 3) fails `kill -0`. A file with **no
PID** can't be `kill -0`'d — under the current hooks this is either a
pre-PID legacy file or a rare `_find_claude_pid` failure (the claude
ancestor had already exited when the hook fired, e.g. a fleet session torn
down mid-write). Since every live session writes a PID, a no-PID file
untouched past `NO_PID_STALE_MIN` (default 30 min, override
`CCG_NO_PID_STALE_MIN`) is stale and gets reaped — so a stuck "working"
tile clears from the menubar in 30 min, not 12 h. A *fresh* no-PID file is
kept (a live session may rewrite it with a PID on its next transition). The
logical-state reconciliation pass uses the same `NO_PID_STALE_MIN` for its
no-PID fallback, so the menubar and dashboard drop these phantoms in
lockstep.

**Rejected alternative (AX-verified pruning):** an earlier version of the
sweep also ran an "AX-verified" pass that queried Ghostty's tab tree via
AppleScript and pruned any state file whose title was missing. We removed
it because the AppleScript query races with Ghostty's own tab-bar redraws
and intermittently returns partial tab lists (empirically, ~14% of queries
omit a tab; ~1% omit multiple). That made the pass spuriously delete state
files for live idle sessions, so the menubar would silently lose entries
over time. The 12 h cap is the trade-off: phantoms can linger up to 12 h,
but real sessions are never wrongly evicted.

The sweep is dispatched in the background by the plugin after it emits
output, so it never blocks menubar rendering. When it prunes anything, it
nudges SwiftBar so the dropdown reflects reality on the next run.

### Logical-state reconciliation (dashboard ↔ menubar convergence)

**Problem:** The menubar and the dashboard once disagreed badly on "right
now" (e.g. menubar showing ~5 live sessions, dashboard ~39). The cause is
an **asymmetry in liveness signals**:

- The **menubar** reads bell-state *files*, which the sweep above actively
  *deletes* the moment the owning claude PID dies (`kill -0` on line 3).
  Dead sessions vanish within one sweep cycle.
- The **dashboard** reads `events.jsonl`, an **append-only log with no
  reaper**. It only learns a session ended when an `end` line is appended,
  and that only happens if the `SessionEnd` hook fires `tab-title.sh end`.
  A crash/kill/closed-tab/reboot skips that hook, so the session's last
  logged state lingers as `working`/`idle` for the full 12 h dashboard
  window. The dashboard is browser JS fetching one file over HTTP — it
  **cannot** probe a PID or list a directory, and a timestamp alone can't
  distinguish a live-but-quiet session (event-log dedup means 40 min of
  work logs one `working` line) from a dead one. So liveness must be
  reconciled *into the log*, server-side.

**Rejected alternative:** raising the dashboard's right-now window (a past
"fix") only traded the opposite bug (live-quiet sessions dropping off) for
this one.

**Decision:** a sweep pass emits a **synthetic `end`** for any
logged-but-dead session, using the same PID-death signal the bell-state
pass uses — so both layers converge by construction. For each
`~/.claude/.ccg/sessions/<sid>` file whose line-1 state ≠ `end`:

- **line-2 PID alive** → keep. **PID dead** → append `end` + remove the
  file.
- **no PID (legacy 1-line file)** → can't prove death, so fall back to the
  12 h hard-age cap.

The synthetic `end`'s `ts` is **`min(now, mtime + 30 min)`**, not `now`.
The logical-state file's mtime equals the last logged transition (dedup
only rewrites it on real changes), and `mtime + 30 min` matches the
dashboard's existing trailing-span cap (`TRAILING_CAP_SEC` in `spanFor`) —
so historical totals and the timeline chart are unchanged; only the
right-now phantom disappears. Emitting at `now` would retroactively
inflate the dead session's working-time. This pass runs even in `notifs`
mode (where no bell-state file exists for working/idle), which is why it
keys off the logical-state file, not the bell-state file. Sandbox via
`CCG_SESSION_STATE_DIR` and `CCG_EVENT_LOG`. (The `ts` is also clamped above
the session's last logged ts — a no-op on the cap path; see [Event
timestamp ordering](#event-timestamp-ordering).)

### Sweep single-flight lock

**Problem:** the plugin dispatches one background sweep per run — the 30 s
poll plus every push refresh, including the one the sweep itself fires
after pruning — with no coordination. Overlapping sweeps read the same
logical-state file, derive the same correction, and both append it, so
`events.jsonl` got duplicate lines (and duplicate deferred notifications).

**Decision:** an `mkdir`-based lock (`mkdir` is atomic; macOS has no
`flock(1)`) at `$(dirname "$CCG_SESSION_STATE_DIR")/sweep.lock` —
`~/.claude/.ccg/sweep.lock` in production, inside the validator's sandbox
automatically (override: `CCG_SWEEP_LOCK`). The holder writes its PID to
`sweep.lock/pid` and removes the lock from an `EXIT` trap (INT/TERM/HUP are
routed through `exit` so the trap fires), and only if the pid file is still
its own. A contending sweep **waits** (polling every 0.1 s, up to
`CCG_SWEEP_LOCK_WAIT` s, default 10) and then runs — after the holder's
rewrites, which it now sees as already-correct — rather than skipping its
cycle; if the wait runs out it exits quietly (the next poll comes within
30 s). A lock whose owner PID is dead, or that is older than 60 s (a sweep
normally takes about a second), is broken so a crashed sweep can't wedge
future ones.

**Rejected alternative (exit immediately on contention):** simpler, but a
push-refresh sweep that lands while the 30 s sweep is running would be
dropped, delaying its corrections by up to a full poll interval.

**Known gap:** two sweeps that both find the *same* stale lock at the same
instant can both break it and both run. Stale locks only exist after a
crash, and the correction pass's re-read-before-append (see [Event
timestamp ordering](#event-timestamp-ordering)) makes a duplicate append
unlikely even then.

### `end` is terminal until resume — dashboard straggler guard

**Problem:** Even with the reconciliation above, the dashboard's "working"
card kept drifting above the menubar. Cause: `events.jsonl` is
append-only, and a `working`/`input`/`watching` event sometimes lands
**after** a session's `end` — a `SubagentStop`/`PostToolUse` straggler
firing during teardown, or the sweep's own synthetic `end` whose
**integer-second** ts lost a same-second tie to a *fractional* straggler
(e.g. synthetic `end` at `670.000` vs a stray `working` at `670.110`). The
dashboard's old "latest event by ts" rule then read the straggler as the
live state and counted a dead session as `working` (and painted a 30-min
phantom open span in the timeline).

**Decision:** the fix lives in `dashboard.html`'s `stripStragglers()`
(sliced by `// <stripStragglers>` markers for the validator): walk each
session's events in ts order, mark `ended` on `end`, **clear it on
`idle`**, and drop any non-`idle` event seen while ended. `end` is
therefore terminal — but a fresh `idle` (a `SessionStart`) reopens the
session, so `claude --continue` / `--resume`, which **reuse the session
id**, keep working. This one rule also absorbs the synthetic-`end` tie
collision, so the sweep's exact ts no longer has to win the race. It's
applied in all **three** per-session loops (`compute` + both daily-trend
functions) so a straggler can neither inflate a right-now card nor paint a
phantom span; the validator asserts all three call sites exist.

**Rejected alternative:** a blanket "exclude any session that ever emitted
`end`" would be simpler but **wrong** — it would drop resumed sessions,
which are legitimately live.

## Plugin display swap: ` | ` → ` — `

**Decision:** State file titles contain ` | ` (from `Claude Code |
<dir>`). SwiftBar uses ` | ` as its parameter separator, so the plugin
swaps to ` — ` in the visible display text. `param1=` strips the leading
`🔔 ` and passes the rest of the title as the icon-agnostic match key for
`focus-ghostty-tab.sh`'s contains-match — see the [AskUserQuestion
corollary](#askuserquestion-bell--tab-title-icon) for why the icon can't
be included.

## Dashboard north-star metric: "Fleet idle on you"

**Context:** most sessions now run in auto mode, so permission bells are
rare and the old bell-centric north-star ("Fleet stalled on you", below)
almost never has enough on-the-hook time to score. In auto mode the fleet
waits on you at a different moment: a session *finishes* and nothing else is
running while you review its output and decide the next prompt.

**Decision:** the headline lever is **fleet-idle share** — wall-clock, not
per-session. A session is *busy* when it is `working` or `agents` (same
engaged/parked split as the bell metric: background agents are real
progress, watching is not). The fleet is busy while ≥1 session is. Gaps
between busy stretches are classified by length:

- **< `MIN_GAP_SEC` (60 s)** — hook noise (the agents↔idle flicker, an
  instant re-prompt). Neither busy nor idle. On real data these were ~31% of
  all gap time; counting them would score flicker, not behavior.
- **60 s – break threshold (`fleetBreakMin` in `config.json`, default 10
  min)** — **fleet idle on you**: you came back and prompted within the
  threshold, so you were around and nothing ran.
- **> threshold** — a break, excluded from both numerator and denominator.

Share = idle gaps ÷ *active time* (busy wall-clock + idle gaps), gated to
`null` under `ACTIVE_MIN_SEC` (1 h) of active time. The open trailing gap
(fleet quiet right now) isn't scored until it closes — it may still become a
break — but the header's fleet pill shows it live ("fleet idle 6m — queue
something") so it's actionable while it's happening.

**Why this measure:** on 30 days of real data (10-min break) it ranges
16–61% per day and tracks behavior — the two most parallel days (avg
1.6–1.9 sessions busy) were the two lowest (16%, 19%). It is moderately
sensitive to the break threshold (each step across 10/15/20/30 min shifts a
typical day by ~3–8pt but keeps the day ranking), not to the bin size (there are
no bins — it's computed on exact intervals via a sweep-line in
`fleetSegments`).

**Why the threshold is a setting (default 10 min):** gap lengths on real
data taper smoothly (1–5 min ≫ 5–15 ≫ 15–30 ≫ 30–60) with no natural elbow
separating review time from a break, so the cutoff is a judgment about your
own working style, not a fact the data reveals. 10 min treats a longer
pause as stepping away rather than charging it as idle. The dashboard
re-reads `config.json` every tick (`breakSecFrom`; missing, non-numeric or
< 1 min falls back to the default), so a change applies without a reload.
Changing it shifts your baseline along with today's value, so the verdict
(which compares against your typical day) stays meaningful at any setting.
**Rejected alternative (prompt-to-prompt "active
intervals"):** inferring presence from `idle→working` transitions fails
because background-task completions also wake the main loop into `working`
without a user prompt, and the event log can't tell them apart.

**Companions (the payoff):** *concurrent share* — busy wall-clock with ≥2
sessions busy ÷ busy wall-clock, now counting `agents` as busy (it used to
count only `working`, under-reading delegated parallel work); gated under
`CONC_MIN_BUSY_SEC` (30 min). *Agent-hours* — summed session-time in
`working` + `agents` per day (throughput). Each 30-day panel's header shows
the rolling-24h value and a delta against the median of the previous
`BASELINE_DAYS` (7) days that scored, so "doing better/worse than usual" is
explicit rather than read off bar heights.

**Percent axes fit the data:** every 30-day percent chart sets its y-max via
`pctAxisMax` — just above the tallest bar, on a 10 step up to 50% and a 20
step above (so the top always lands on a tick) — instead of pinning 100%,
which squashed low-share charts flat.

**24h fleet-activity chart:** stacked bars of *average* sessions per 5-min
bin (fractional, so a 2-min burst isn't erased the way the old
dominant-state rule erased it) — working, background agents, bells — over a
full-height red wash whose height is the share of the bin the fleet was idle
on you, plus a dashed line at the average busy count. Leading empty hours
are trimmed (`firstShownBin`, 1 h lead-in) so the working day fills the
width. It replaced a five-band stacked area chart whose translucent fills
overlapped and which showed state counts without saying where time was
lost.

**Verdict banner:** `verdictFor(idle, conc, stall, base)` is pure (sliced
out by `// <verdictFor>` markers for the validator) with precedence: bells
(bell stall ≥ 50% — rare, but one allow rule fixes it) → quiet (idle gated)
→ idle-critical (≥ 50%, a fixed floor) → idle-high (worse than your typical
day) → fanout (concurrent share worse than your typical day) → good (on par
or better on both). **Fleet-idle dominates concurrency** for the same
reason stall used to: idle fleet time is wall-clock you lost; low
concurrency is only opportunity cost.

**Why the middle cut-offs are relative, not fixed:** the first version used
fixed 35% idle / 30% concurrency cut-offs, eyeballed from one month of data.
Fixed cut-offs stop pushing once you clear them — the banner would read
"good" forever. Comparing against `base` (the same median-of-previous-7-
active-days baseline the panel deltas use) keeps the bar moving with you.
Three deliberate exceptions: the **50% idle floor** stays absolute so a
genuinely bad day is always flagged, even when your typical is worse;
`VERDICT_BAND` (±2pt) counts values near your typical as on par so a
rolling-24h value hovering at the baseline doesn't flip the banner every
tick (a smoothing choice, not a quality bar); and with **no baseline** for
a lever (new install, thin history) that lever falls back to the old
absolute cut-off. The fleet helpers live between `// <fleetMetrics>`
markers and are validator-tested on a synthetic fleet.

## Bell section metric: "Fleet stalled on bells"

Demoted from north-star to the dashboard's lower "Permission bells"
section (it was the headline before auto mode). Its definition and the
reasoning below are unchanged.

**Decision:** the bell-stall metric is **fleet-stall share**, not
a per-bell latency. Per 5-min bin: a bin is *stalled* when ≥1 session is
awaiting input AND zero sessions are working. Share = stalled bins ÷
**bell-pending bins** (bins with ≥1 session awaiting input). Reads as "of
the time I was on the hook, how much did I waste with no agent making
progress."

The reasoning behind every choice in its definition (arrived at
empirically against real `events.jsonl` data — re-deriving it from scratch
is expensive, so it's recorded here):

**Rejected alternative (median/p90 per bell):** any central tendency over
"the bells that survive" suffers two biases the user actively hits:
*survivorship* (automating trivial bells removes the easy members, so the
median of what's left rises even at constant behavior) and *queueing
inflation* (more parallel agents → each bell's latency includes time spent
serving other bells, Little's Law). Both make the number a moving goalpost
that punishes good behavior. Median and p90 are kept only as
**diagnostics** (bottom row), never as the goal.

**Why bell-pending bins as denominator, not "any engaged time":** the
bell-pending denominator gives a readable dynamic range (~20–60% on real
days) vs. the flat ~4–5% you get dividing by all-engaged time, which
under-reads as a lever. Verified: same stalls read 5% (engaged denom) vs
27% (bell-pending denom) on the same day.

The metric is *composition-invariant* (trimming easy bells doesn't move
it) and *concurrency-correct* (wall-clock bins, not summed-per-session, so
more agents don't inflate it) — the two properties median/p90 lack.

**Watching counts as idle:** A `watching` session is parked; only a
background monitor is alive, which isn't *your* forward progress. So
`watching` is excluded from both the stalled numerator and the engaged
denominator — a bell pending while only a monitor ticks still counts as a
stall. (Chosen deliberately over treating watching as activity.)

**Agents-running counts as engaged, the opposite of watching:** A session
in the `agents` state has a background Agent/Task/Workflow actually
delegating work, not just observing — real progress toward the fleet's
goal. So a bell pending while a background agent runs elsewhere is NOT a
stall: `agents` is added alongside `working` in the stalled-bin check
(`w === 0 && ag === 0`). This is the deliberate mirror image of the
watching decision above — the two states look superficially similar (both
are refinements of `idle`) but have opposite treatment because one is
passive observation and the other is active delegated work.

**Why the gate is on bell-pending bins, not bell count/session
count/work time:** `STALL_MIN_SAMPLE = 12` (= 1 h on the hook) gates on the
metric's own denominator — the textbook precision gate, since standard
error of a proportion is governed by *its* `n`. The empirical clincher:
bell-count/session/work-time gates are *anti-correlated* with reliability
on real data — e.g. 05-13 (67 bells, 387 work-min, but only 9 bell-pending
bins → noisy 67%) vs 05-24 (25 bells, 87 work-min, but 220 bell-pending
bins → the genuine worst day at 100%). Any activity-based gate hides 05-24
(low bells) while showing 05-13 (high bells) — exactly backwards. Only the
bell-pending-bin gate ranks them correctly. Below the floor the 24h card
shows `—` and chart days render blank (tooltip: "Too few bells to score").

**Why 5-min bins:** the stall % is bin-invariant from 1–10 min on real data
(26/28/27/25%), so the choice isn't an artifact. 5 min is the sweet spot
because its gate floor lands at a meaningful 1 h (12 bins) — at 1 min the
floor would be a useless 12 min, at 15 min the dominant-state rule erases
fast bells entirely (a 4-min bell never dominates a 15-min bin →
on-the-hook collapses to 0). Finer bins (2 min) capture sub-5-min bells
more faithfully but cost chart smoothness; only switch if rewarding
sub-5-min responsiveness becomes a goal.
