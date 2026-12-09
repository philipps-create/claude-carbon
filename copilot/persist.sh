#!/usr/bin/env bash
# copilot/persist.sh — Copilot CLI agentStop / sessionEnd hook: records the session's CO2
# and AI credits in ~/.copilot/claude-carbon/carbon.db, from its event log (copilot/lib.sh).
# Copilot runs it with the event as JSON on stdin: sessionId and cwd (session_id under the
# Claude Code event names). Cumulative and idempotent: every turn rewrites the row with
# the whole session. Must exit 0 silently whatever happens.

[ -t 0 ] && exit 0
INPUT="$(cat 2>/dev/null)" || exit 0
[ -n "$INPUT" ] || exit 0
command -v jq >/dev/null 2>&1 && command -v sqlite3 >/dev/null 2>&1 || exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=copilot/lib.sh
. "${SCRIPT_DIR}/lib.sh"

# Not set up yet: nothing to write into
[ -f "$COP_DB" ] || exit 0
cop_init_db >/dev/null 2>&1 || exit 0

SESSION_ID="$(printf '%s' "$INPUT" | jq -r '.sessionId // .session_id // ""' 2>/dev/null)" || exit 0
case "$SESSION_ID" in ''|*/*|*..*) exit 0 ;; esac
CWD="$(cc_path "$(printf '%s' "$INPUT" | jq -r '.cwd // ""' 2>/dev/null)")"
BRANCH=""
if [ -n "$CWD" ] && [ -d "$CWD" ] && command -v git >/dev/null 2>&1; then
  TOP="$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || true)"
  [ -n "$TOP" ] && BRANCH="$(cc_git_branch "$TOP")"
fi

cop_persist "$SESSION_ID" "$CWD" "$BRANCH" || true

# A PR report waiting for this answer's tokens (see scripts/pr-hook.sh)
if [ -n "$(ls -A "${COP_DATA_DIR}/pr-pending" 2>/dev/null)" ]; then
  cc_detach bash "${COP_REPO_DIR}/scripts/pr-flush.sh"
fi
exit 0
