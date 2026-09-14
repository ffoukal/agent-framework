#!/usr/bin/env bash
# tests/task-scripts.sh — regression tests for the installed task scripts
# (agent-task-new, agent-task-check, agent-plan) against a fresh install.
# Framework-dev only: not installed into consumer repos. Run from the repo root.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST=$(mktemp -d)
trap 'rm -rf "$DEST"' EXIT
FAILS=0

pass() { echo "ok    $1"; }
failt() { echo "FAIL  $1" >&2; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /' >&2; FAILS=$((FAILS + 1)); }

git -C "$DEST" init -q
git -C "$DEST" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
"$ROOT/install.sh" "$DEST" >/dev/null 2>&1 || { echo "install.sh failed" >&2; exit 1; }
S="$DEST/.agents/scripts"

# 1. A feature task fresh from the template passes agent-task-check.
NEW_OUT=$("$S/agent-task-new" feat "goal" 2>&1)
if OUT=$("$S/agent-task-check" feat 2>&1); then
  pass "fresh feature task passes agent-task-check"
else
  failt "fresh feature task passes agent-task-check" "$OUT"
fi

# 2. agent-task-new points at the task-protocol skill, not AGENTS.md.
if printf '%s' "$NEW_OUT" | grep -q 'task-protocol'; then
  pass "agent-task-new points at the task-protocol skill"
else
  failt "agent-task-new points at the task-protocol skill" "$NEW_OUT"
fi

# 3. A fresh chore/fix task passes too.
for t in chore fix; do
  "$S/agent-task-new" "$t-task" "goal" >/dev/null 2>&1
  sed -i.bak -E "s/^type:[[:space:]]*feature/type: $t/" "$DEST/.agents/tasks/$t-task/progress.md"
  if OUT=$("$S/agent-task-check" "$t-task" 2>&1); then
    pass "fresh $t task passes agent-task-check"
  else
    failt "fresh $t task passes agent-task-check" "$OUT"
  fi
done

# 4. A linked-but-missing plan (with a trailing comment) is reported as a missing
#    plan, not as a feature-list invariant violation.
sed -i.bak -E 's|^plan:.*|plan: docs/plans/nope.md   # feature: docs/plans/...|' \
  "$DEST/.agents/tasks/feat/task.md"
OUT=$("$S/agent-task-check" feat 2>&1) && failt "missing plan file fails agent-task-check" "$OUT"
if printf '%s' "$OUT" | grep -q 'plan file not found' \
   && ! printf '%s' "$OUT" | grep -q 'violate the feature-list invariants'; then
  pass "missing plan file is reported as missing, not as an invariant violation"
else
  failt "missing plan file is reported as missing, not as an invariant violation" "$OUT"
fi

# 5. agent-plan resolves a commented plan: link to the file (not to "path # comment").
mkdir -p "$DEST/docs/plans"
printf '# Plan\n\n## Tasks\n' > "$DEST/docs/plans/nope.md"
OUT=$("$S/agent-plan" status feat 2>&1)
if printf '%s' "$OUT" | grep -q 'plan file not found\|no plan:'; then
  failt "agent-plan resolves a plan: link with a trailing comment" "$OUT"
else
  pass "agent-plan resolves a plan: link with a trailing comment"
fi

# 6. The orchestrator adapter cannot edit files; phase agents cannot dispatch.
if grep -q '^disallowedTools: Edit, Write, NotebookEdit$' "$DEST/.claude/agents/orchestrator.md" \
   && grep -q '^disallowedTools: Agent$' "$DEST/.claude/agents/implementer.md"; then
  pass "orchestrator adapter denies edit tools; phase agents deny Agent"
else
  failt "orchestrator adapter denies edit tools; phase agents deny Agent" "$(head -6 "$DEST/.claude/agents/orchestrator.md")"
fi

# 7. agent-progress: set rewrites frontmatter (keeping comments); log trims to 5.
"$S/agent-progress" set status IN_PROGRESS --task feat >/dev/null
for i in 1 2 3 4 5 6 7; do "$S/agent-progress" log orchestrator "entry $i" --task feat >/dev/null; done
P="$DEST/.agents/tasks/feat/progress.md"
N=$(awk '/^## Recent log/{f=1;next} f&&/^## /{exit} f&&/^### /{n++} END{print n+0}' "$P")
if grep -qE '^status: IN_PROGRESS +# READY' "$P" && [ "$N" -eq 5 ] \
   && grep -q 'entry 7' "$P" && ! grep -q 'entry 2$' "$P"; then
  pass "agent-progress set keeps comments; log keeps the newest 5"
else
  failt "agent-progress set keeps comments; log keeps the newest 5" "$(cat "$P")"
fi

# 8. Agent mode: fresh task marks Commit request N/A and passes the check.
#    (Run from inside the scratch repo: base_commit and the commit checks use cwd git.)
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
cd "$DEST"
sed -i.bak -E 's/^([[:space:]]*mode:[[:space:]]*)human-gated/\1agent/' .agents/project/config.yml
git add -A >/dev/null && git commit -q -m "chore: install"
"$S/agent-task-new" agentmode "goal" >/dev/null 2>&1
AP="$DEST/.agents/tasks/agentmode/progress.md"
if grep -q '^N/A (agent mode' "$AP" && OUT=$("$S/agent-task-check" agentmode 2>&1); then
  pass "agent-mode task marks Commit request N/A and passes agent-task-check"
else
  failt "agent-mode task marks Commit request N/A and passes agent-task-check" "${OUT:-$(cat "$AP")}"
fi

# 9. agent-commit refuses to leave an untracked file out of the boundary, and --leave
#    lets a deliberate exclusion through.
echo a > a.txt; echo t > a_test.txt; mkdir -p docs/tasks; echo r > docs/tasks/resume.md
if OUT=$("$S/agent-commit" "feat: a" a.txt --leave docs/tasks --task agentmode 2>&1); then
  failt "agent-commit refuses left-out changes" "$OUT"
elif printf '%s' "$OUT" | grep -q 'a_test.txt' && ! printf '%s' "$OUT" | grep -q 'resume.md'; then
  pass "agent-commit refuses left-out changes (honoring --leave)"
else
  failt "agent-commit refuses left-out changes (honoring --leave)" "$OUT"
fi

# 10. agent-commit records the SHA in ## Commits, and the commit check still passes
#     after the Recent log rotates.
OUT=$("$S/agent-commit" "feat: a" a.txt a_test.txt --leave docs/tasks --task agentmode 2>&1)
SHA=$(git rev-parse --short=7 HEAD)
for i in 1 2 3 4 5 6; do "$S/agent-progress" log implementer "rot $i" --task agentmode >/dev/null; done
if grep -q "^- $SHA feat: a" "$AP" && OUT2=$("$S/agent-task-check" agentmode 2>&1); then
  pass "agent-commit records ## Commits; commit check survives log rotation"
else
  failt "agent-commit records ## Commits; commit check survives log rotation" "$OUT
${OUT2:-}"
fi

# 11. agent-plan set done rejects a SHA that predates the task, accepts "uncommitted".
printf '# Plan\n\n## Tasks\n### T1 — thing\n- verify: true\n- state: active\n- evidence: -\n' > docs/plans/p.md
sed -i.bak -E 's|^plan:.*|plan: docs/plans/p.md|' .agents/tasks/agentmode/task.md
OLD=$(git rev-list --max-parents=0 HEAD | cut -c1-7)
if OUT=$("$S/agent-plan" set T1 done "$OLD · ok" --task agentmode 2>&1); then
  failt "agent-plan rejects evidence SHA older than base_commit" "$OUT"
elif OUT=$("$S/agent-plan" set T1 done "uncommitted · ok" --task agentmode 2>&1) \
     && OUT=$("$S/agent-plan" set T1 done "$SHA · ok" --task agentmode 2>&1); then
  pass "agent-plan rejects a pre-task SHA; accepts uncommitted and a task commit"
else
  failt "agent-plan accepts uncommitted and a task commit" "$OUT"
fi
cd "$ROOT"

[ "$FAILS" -eq 0 ] && echo "All task-script tests passed." || echo "$FAILS test(s) failed." >&2
[ "$FAILS" -eq 0 ]
