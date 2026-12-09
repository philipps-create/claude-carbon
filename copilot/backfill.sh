#!/usr/bin/env bash
# copilot/backfill.sh — records every Copilot CLI session still on disk
# (~/.copilot/session-state/*/events.jsonl) in ~/.copilot/claude-carbon/carbon.db.
# Idempotent: a session already recorded is rewritten from its log with the same figures,
# a frozen row is left alone. Sessions with no model call are skipped.
# Usage: backfill.sh [--quiet] [--recent]
#   --recent  only the logs written since the database last was: the sessions still running
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=copilot/lib.sh
. "${SCRIPT_DIR}/lib.sh"
QUIET=0
RECENT=0
for ARG in "$@"; do
  case "$ARG" in
    --quiet) QUIET=1 ;;
    --recent) RECENT=1 ;;
    *) echo "Usage: backfill.sh [--quiet] [--recent]" >&2; exit 2 ;;
  esac
done
[ -f "$COP_DB" ] || RECENT=0
# The reference is taken once: every write below moves the database's own mtime. A log
# written in the same second as the database is read again (cc_mtime is in seconds).
SINCE=0
[ "$RECENT" = "1" ] && SINCE="$(cc_mtime "$COP_DB")"

cop_init_db || { echo "Error: cannot create ${COP_DB}" >&2; exit 1; }

DONE=0
SKIPPED=0
for DIR in "${COP_STATE_DIR}"/*/; do
  SID="$(basename "$DIR")"
  [ -f "${DIR}events.jsonl" ] || continue
  [ "$RECENT" = "1" ] && [ "$(cc_mtime "${DIR}events.jsonl")" -lt "$SINCE" ] && continue
  if cop_persist "$SID"; then DONE=$((DONE + 1)); else SKIPPED=$((SKIPPED + 1)); fi
done

[ "$QUIET" = "1" ] || echo "Copilot sessions recorded: ${DONE} (skipped, no model call: ${SKIPPED})"
exit 0
