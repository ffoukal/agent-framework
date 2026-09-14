---
name: orchestrating-agents
description: Methodology for advancing a task's pipeline by dispatching each autonomous phase as a subagent with the model resolved from config.yml. Used by the orchestrator (nested dispatch) and by the /task command routing. Use when orchestrating the persistent agent system.
# agent-framework:managed  — do NOT remove this marker; update.sh uses it to know this
# skill is framework-owned (replaceable). Team-owned skills omit the marker.
---

# Orchestrating agents

Dispatch a fresh subagent per pipeline phase, integrate its result from the repo state,
and advance — returning to the human only where they are genuinely needed. This is
CLI-agnostic: it describes the method; each CLI executes it with its own subagent
primitive.

## Topology (who runs where)

The human's entry point is **`/task`** in the main session. Three layers:

- **Main session** (any model — it pays almost nothing): routes `/task`, holds the
  interactive phases (`intake`, `specifier`) and `/task change`, dispatches the
  orchestrator (or a phase agent directly — see short-circuit below), relays its
  report.
- **Orchestrator** (layer-1 subagent, model fixed by its generated adapter — never the session's):
  runs the loop below. It cannot talk to the human — a gate means *write state to
  disk and return*. Each `/task` gets a fresh orchestrator that resumes from disk.
- **Phase agents** (layer-2 nested subagents, models from their adapters): do the
  actual work, write everything to `task.md`/`progress.md`/durable docs, reply with
  ≤10 lines.

This keeps coordination context short (a gate ends the orchestrator) and cheap (its
model never inherits from the session). The spawn depth is capped at 2 by the
installer (`CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`), phase-agent adapters deny the
Agent tool, and the orchestrator's adapter denies Edit/Write/NotebookEdit — the
topology is enforced, not advisory.

### The orchestrator never implements

It coordinates; it does not touch source, tests, config, or docs — not even a
one-line fix, not even when a verify run shows the cause. Its only writes are
scripted: `agent-plan set` (Task state), `agent-progress set|log` (progress.md
frontmatter and Recent log). Everything else is a phase agent's job. When tempted to
"just fix it", dispatch an implementer with the evidence instead — that is the
separation between doing the work and declaring it done.

### Dispatching is the request

The human ran `/task`: dispatching subagents is exactly what they asked for, so any
general guidance to avoid spawning agents unless asked does not apply here. On CLIs
where subagents run **asynchronously** (Claude Code): after each dispatch, wait for
its completion notification — do no other work meanwhile, never dispatch a second
implementer in parallel, and never return to the caller while a subagent is still
running.

### Short-circuit: skip the orchestrator for short pipelines

`chore`/`fix` pipelines are at most two phases (`implement → review`). Spinning up an
orchestrator subagent just to decide "dispatch implementer, then reviewer" costs a
whole extra subagent round-trip (its own protocol load, `project.md`/`config.yml`
reads, dispatch decision, `progress.md` write) for a decision cheap enough to make
directly. So: if `progress.md` frontmatter `type` is `chore` or `fix`, the entry point
(main session, or the manual flow) dispatches the current phase's agent **directly** —
layer 1, no orchestrator — and runs the same loop (dispatch → integrate → repeat until
a gate) itself. `feature` and multi-phase `spike`/`debug` pipelines keep the
orchestrator; the isolation and cheap-coordination-model benefit earns its cost there.
This does mean chore/fix coordination runs on the dispatcher's own model rather than
the orchestrator's tier — a deliberate trade given the pipeline is only 1–2
dispatches.

## Core principles

- **Fresh subagent per phase.** Never let a subagent inherit session history — hand
  it exactly the context it needs and nothing more.
- **The repo is the memory.** Every dispatched subagent runs the full shutdown protocol
  (writes its output into `task.md` or the durable doc, updates `progress.md` —
  frontmatter, `## Next`, Recent log — runs `agent-task-check`). So any death —
  orchestrator returning at a gate, a session closing — resumes cleanly from disk.
- **Reports are ≤10 lines.** The dispatcher integrates from `progress.md`, not from
  the report; a long report is duplicated cost.
- **English only.** All files written to the repo are in English (see `AGENTS.md`).

## The loop (orchestrator)

1. Read `.agents/project/config.yml` and `progress.md`. Note `commits.mode` and any
   `stop_at`.
2. Identify the current phase and its agent.
3. **Return to the caller** if:
   - the phase is **interactive** (`intake`, `specifier`) — they need a live
     conversation a subagent cannot hold;
   - a **hard gate** is pending: `NEEDS_HUMAN` | `BLOCKED` | `AWAITING_COMMIT`, or a plan
     awaiting approval;
   - the **`stop-at`** boundary is reached.
   Update `progress.md` first (`agent-progress set|log`); the report says exactly what the human must do and that
   `/task` resumes.
4. Otherwise **dispatch the phase agent as a nested subagent**:
   - **Model:** resolve `models.agents[<agent>].tier`, then
     `models.mapping[tier][<your-cli>]`. On Claude Code, dispatch by the agent's subagent
     type so its `.claude/agents/<agent>.md` model applies; on OpenCode, its
     `.opencode/agent/<agent>.md` model applies.
   - **Effort** is advisory: fold `models.agents[<agent>].effort` into the brief
     (e.g. "think harder for a high-effort review"). `model` is the routed knob.
   - **Brief (isolated):** task id, phase, `commits.mode`, and the "Read first / Do /
     Stop when / Expected writes" from the `## Next` section of `progress.md`. Do not
     paste your history. Require a ≤10-line reply. Because the brief inlines
     `commits.mode` and the resolved model/effort, the dispatched agent skips its own
     `project.md`/`config.yml` reads (task-protocol skill's startup step 0) — it
     trusts the brief instead.
   - **Instruction:** follow the normal shutdown protocol before returning.
   - **Wait** for the completion notification before step 5.
5. **Integrate:** re-read `progress.md` (`agent-task-next` / `agent-task-status`).
   - verdict `CHANGES_REQUESTED` → next agent is `implementer` (loop);
   - `BLOCKED` | `NEEDS_HUMAN` → return, surfacing what is needed;
   - task `APPROVED` | `DONE` → return;
   - else advance to the next phase.
6. **Context gate check:** if your own context usage has reached
   `context.compact_gate` (config.yml, default 40% of the window), return now instead
   of dispatching another phase — report progress and that `/task` continues fresh
   from disk. Returning early is lossless; a bloated coordinator is not.
7. Repeat from step 2 — honoring the granularity in the brief (see below).

## Implement phase — one implementer dispatch per plan Task

Phase agents cannot dispatch subagents (Agent tool denied, depth capped at 2). So a
brief that spans multiple plan Tasks and tells the implementer to "go task-by-task"
(e.g. quoting `superpowers:subagent-driven-development`) cannot actually get a fresh
subagent per task — the implementer executes every task in one growing conversation
instead, which is exactly the unbounded-context growth this topology exists to avoid.
Fresh-subagent-per-task is only possible at the layer that holds the Agent tool: the
orchestrator. So when the plan decomposes the current commit boundary into multiple
numbered Tasks, the orchestrator — not the implementer — runs that loop:

- Get the Task with `.agents/scripts/agent-plan next` — **never by reading the plan
  file**. It returns the ~4 lines that are already the brief (id, behavior, verify
  command, state). Mark it `active` (`agent-plan set Tn active`) before dispatching:
  the script refuses a second `active` Task, which is how **WIP=1** is enforced without
  anyone having to police it.
- For that Task, dispatch a **separate, fresh** `implementer` subagent whose brief
  contains only: the `agent-plan next` output, the interfaces/decisions from
  immediately preceding Tasks that aren't recoverable from `git diff` alone, and
  whether this Task closes the commit boundary or hands off to the next dispatch.
- The implementer runs the Task's `verify` and reports the result. Check it — re-run
  `verify` yourself if the report is vague — then close the Task with
  `agent-plan set Tn done "<evidence>"`: `"<sha> · <result>"` only when the Task's
  changes are in that commit (the script rejects a SHA outside
  `base_commit..HEAD`), otherwise `"uncommitted · <result>"`. The implementer never
  promotes its own Task to `done` — separating who does the work from who declares it
  done is the whole point, and here it costs one script call.
- **If `verify` fails (or the implementer reports it could not finish): never fix it
  yourself.** Dispatch ONE fresh implementer for the same Task whose brief carries the
  `agent-plan show Tn` output plus the compact failure (the failing command and its
  last ~20 lines). If that attempt fails too, `agent-plan set Tn blocked`,
  `agent-progress set status BLOCKED`, log the failure, and return — a blocked Task is
  a gate for the human.
- Do not advance to the next Task while the current one is `active`.
- **Mid-boundary Task** (more Tasks remain before the boundary's commit): the
  implementer leaves the working tree uncommitted; after closing the Task,
  `agent-progress log orchestrator "T7 done, uncommitted — see task.md"` so the next
  brief can point at it without re-pasting history, then loop to the next Task
  without returning to the caller.
- **Boundary-closing Task** (the last Task before a commit boundary) — depends on
  `commits.mode`:
  - `agent`: **not a gate.** The implementer commits the whole boundary with
    `.agents/scripts/agent-commit "<message>" <paths>` (it refuses if any change would
    be left out, and records the SHA in `progress.md` `## Commits`). Close the Task with
    that SHA and continue with the next Task.
  - `human-gated`: the implementer fills `## Commit request` and sets
    `AWAITING_COMMIT` — that is a gate, so step 3 applies and the orchestrator returns.
- A plan with no Task decomposition (a `fix`'s Diagnosis, a `chore`'s brief) has
  nothing to split — dispatch the implementer once for the whole span, as usual.
- This sub-loop still counts against the context-gate check (step 6): if the
  orchestrator's own context crosses `context.compact_gate` mid-span, return now — the
  next `/task` resumes the remaining Tasks from `progress.md`/the plan, at zero cost.

**Parallel Tasks (opt-in).** The loop above is sequential by default, and that default
stands: two implementers editing one working tree corrupt each other, and your review
attention — not agent throughput — is the serial resource anyway. Only when the human
explicitly asks for parallelism AND the Tasks are independent (disjoint files, no
shared interface being introduced): give each implementer its own **git worktree**, one
Task each, and merge them back one at a time, running the verify command after each
merge. Without worktree isolation, do not parallelize.

This is strictly an orchestrator-side loop. Never write a phase-agent brief that asks
the implementer to dispatch subagents itself or to "go task-by-task" on its own — it
has no Agent tool and will silently degrade to one long dispatch.

## Granularity (human control point)

The human decides per invocation, and the main session passes it in the brief:

- **`/task`** → loop until a gate, an interactive phase, or `DONE`.
- **`/task step`** → ONE iteration of the loop (steps 1–5), then return reporting what
  ran and what the next phase would be. Never chain a second phase, even gate-free.
- **`/task stop after <phase>`** → loop until that phase completes, then return.

Everything else (briefs, model resolution, gates, commit modes) is identical.

## Mid-task definition changes (`/task change`)

Definition changes run in the **main session**, never inside the orchestrator:
log the decision in task.md "Evolution & human decisions"; update the spec (feature)
or Diagnosis (fix) if affected — re-run the approval gate if acceptance criteria
moved; check the plan against the updated spec and re-plan only the affected parts;
rewind `progress.md` (phase + `## Next`) to the earliest affected phase, confirming
the rewind with the human first. Work already done that remains valid is kept — the
updated plan marks it done. An orchestrator that *detects* a scope change returns
`NEEDS_HUMAN` instead of deciding.

## Commit modes

- `human-gated` (default): the orchestrator returns at each commit boundary
  (`AWAITING_COMMIT`); the human commits, then `/task` continues. Note this returns
  once per boundary — for multi-boundary plans, `agent` mode keeps the flow unbroken.
- `agent` (recommended when orchestrating): the `implementer` subagent commits each
  boundary with `agent-commit` and the loop continues — a boundary is never a gate in
  this mode. Push is always human.

## Manual fallback (no subagent dispatch, or no nesting)

If the CLI cannot dispatch subagents at all: do not dispatch. For each phase, resolve
the agent's model/effort as above, write it into the "Agent to use" of `progress.md`
`## Next`, and tell the human to run that phase (ideally in a fresh session with that
model). If the CLI dispatches subagents but cannot nest them, run the loop in the main
session and dispatch phase agents directly (layer 1) — and keep that session on a
cheap model, because coordination context accumulates there. Either way the pipeline
advances through the repo state.

## Never

Edit source/tests/docs yourself or fix a failing verify (dispatch instead); return
while a subagent is still running; override the git rules, the plan-approval gate, or
the commit mode; auto-resolve
`NEEDS_HUMAN`/`BLOCKED`; absorb a scope/definition change silently; push; or run
interactive phases as subagents.
