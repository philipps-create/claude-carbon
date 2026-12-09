#!/usr/bin/env bash
# copilot/statusline.sh — Copilot CLI status line: the session's estimated CO2 and its
# AI credits, live, plus today's CO2 across all Copilot sessions.
#   🌿 12gCO₂ · 23.4 AIC · today 85gCO₂
# Copilot runs it with the session status as JSON on stdin (session_id, transcript_path,
# cwd, model, ...). The session's figures are read from its event log at each refresh
# (copilot/lib.sh), so they include the answer in progress and its subagents; today's
# other sessions come from the database the hooks write.
# Usage: ... | statusline.sh             the full line
#        ... | statusline.sh --segment   "12gCO₂ · 23.4 AIC" only, to embed in another status line

[ -t 0 ] && exit 0
SEGMENT=0
[ "${1:-}" = "--segment" ] && SEGMENT=1
INPUT="$(cat 2>/dev/null)" || INPUT=""
command -v jq >/dev/null 2>&1 || { echo "🌿 claude-carbon: jq missing"; exit 0; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=copilot/lib.sh
. "${SCRIPT_DIR}/lib.sh"

SESSION_ID="$(printf '%s' "$INPUT" | jq -r '.session_id // .sessionId // ""' 2>/dev/null)"
if [ -z "$SESSION_ID" ]; then
  TP="$(printf '%s' "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null)"
  [ -n "$TP" ] && SESSION_ID="$(basename "$(dirname "$TP")")"
fi
case "$SESSION_ID" in */*|*..*) SESSION_ID="" ;; esac

CO2=0
AIC=0
USAGE=""
FILE="$(cop_events_file "$SESSION_ID")" && USAGE="$(COP_TOKENCLIMATE_NO_FETCH=1 cop_session_usage "$SESSION_ID" "$FILE")"
if [ -n "$USAGE" ]; then
  IFS="	" read -r _ _ _ _ _ _ _ CO2 AIC <<EOF
$(printf '%s\n' "$USAGE" | grep '^T	')
EOF
fi
case "$CO2" in ''|*[!0-9.]*) CO2=0 ;; esac
case "$AIC" in ''|*[!0-9.]*) AIC=0 ;; esac
SEG="$(cop_fmt_co2 "$CO2") · $(cop_fmt_aic "$AIC")"
MISSING="$(printf '%s\n' "$USAGE" | LC_ALL=C awk -F'\t' '$1 == "X" { if (n++) printf ", "; printf "%s", $2 } END { if (n) print "" }')"
[ -n "$MISSING" ] && SEG="${SEG} · no CO2 factor: ${MISSING}"

if [ "$SEGMENT" = "1" ]; then
  printf '%s\n' "$SEG"
  exit 0
fi

# Today, local time: the other sessions' hours in the database, and this session's hours
# from its log (the database lags by up to one turn)
TODAY=""
if [ -f "$COP_DB" ] && command -v sqlite3 >/dev/null 2>&1; then
  LIVE="$(printf '%s\n' "$USAGE" | LC_ALL=C awk -F'\t' -v q="'" '
    $1 == "Y" && $2 ~ /^[0-9-]+T[0-9][0-9]$/ && $9 ~ /^[0-9.]+$/ {
      if (n++) printf " UNION ALL "
      printf "SELECT CAST(strftime(%s%%s%s, %s%s:00:00%s) AS INTEGER) AS at, %s AS g", q, q, q, $2, q, $9
    }')"
  [ -n "$LIVE" ] || LIVE="SELECT 0 AS at, 0 AS g WHERE 0"
  SID_SQL="$(cc_sql_quote "$SESSION_ID")"
  LO="$(cc_local_epoch "$(date +%Y-%m-%d)")"
  HI="$(cc_local_epoch "$(date +%Y-%m-%d)" '+1 day')"
  TODAY="$(cc_sql -readonly -cmd ".timeout 300" "$COP_DB" "$(cc_slices_with "$COP_DB" 300), live AS (${LIVE})
    SELECT COALESCE((SELECT SUM(co2_grams) FROM slices WHERE sid <> ${SID_SQL} AND at >= ${LO} AND at < ${HI}), 0)
         + COALESCE((SELECT SUM(g) FROM live WHERE at >= ${LO} AND at < ${HI}), 0);" 2>/dev/null || true)"
  case "$TODAY" in ''|*[!0-9.e+-]*) TODAY="" ;; esac
fi

LINE="🌿 ${SEG}"
[ -n "$TODAY" ] && LINE="${LINE} · today $(cop_fmt_co2 "$TODAY")"
printf '%s\n' "$LINE"
exit 0
