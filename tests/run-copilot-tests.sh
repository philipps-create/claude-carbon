#!/usr/bin/env bash
# run-copilot-tests.sh: the GitHub Copilot CLI adapter (copilot/) against synthetic session
# logs in a throwaway COPILOT_HOME; the real ~/.copilot is never read or written.
#   1. usage records: Claude factors for Claude models, TokenClimate factors for the others,
#      a duplicated record counted once, a fork's copied record left out, a BYOK call at 0
#   2. TokenClimate parsing, aliases, cache behavior, and missing-factor handling
#   3. persist.sh writes the row, its per-model and hour rows (sums match), keeps a frozen row
#   4. recompute.sh leaves Copilot rows alone
#   5. the status line, /carbon-report and the PR report speak Copilot and AI credits
#   6. setup.sh keeps another status line, --replace takes its place, --uninstall restores
# Dependencies: sqlite3, jq, awk, git.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
for c in sqlite3 jq awk git; do
  command -v "$c" >/dev/null 2>&1 || { echo "FAIL: $c is required" >&2; exit 1; }
done

TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/claude-carbon-copilot-tests.XXXXXX")"
TMPROOT="$(cd "$TMPROOT" && pwd -P)"
trap 'rm -rf "$TMPROOT"' EXIT
mkdir -p "$TMPROOT/bin"
cat >"$TMPROOT/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "unexpected curl $*" >>"${COPILOT_HOME}/curl-calls"
exit 99
EOF
chmod +x "$TMPROOT/bin/curl"
PATH="$TMPROOT/bin:$PATH"
export PATH
export COPILOT_HOME="${TMPROOT}/home"
unset CLAUDE_CARBON_DB CLAUDE_CONFIG_DIR COP_CONFIG_DIR
export CLAUDE_CARBON_NO_OPEN=1 CLAUDE_CARBON_NO_PR_AUTO=1
mkdir -p "$COPILOT_HOME/session-state"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
ko() { FAIL=$((FAIL + 1)); echo "FAIL: $1" >&2; }
eq() { if [ "$2" = "$3" ]; then ok; else ko "$1: expected '$3', got '$2'"; fi; }
has() { case "$2" in *"$3"*) ok ;; *) ko "$1: '$3' not in output: $2" ;; esac; }
near() { if awk -v a="$2" -v b="$3" 'BEGIN { d = a - b; exit !(d < 1e-6 && d > -1e-6) }'; then ok; else ko "$1: expected $3, got $2"; fi; }

# usage <ts> <sid-of-record> <usageId> <model> <kind> <input> <cache read> <cache write> <output> <nanoAiu> <in price> <out price>
usage() {
  jq -cn --arg ts "$1" --arg src "$2" --arg uid "$3" --arg m "$4" --arg kind "$5" \
    --argjson i "$6" --argjson cr "$7" --argjson cw "$8" --argjson o "$9" --argjson n "${10}" \
    --argjson pin "${11}" --argjson pout "${12}" --arg init "${13:-agent}" '
    {type: "session.usage_record", timestamp: $ts, id: $uid,
     data: {usage: {accounting: {sourceSessionId: $src, usageId: $uid}, model: $m,
       initiator: $init, provider: {kind: $kind}, inputTokens: $i, cacheReadTokens: $cr, cacheWriteTokens: $cw, outputTokens: $o,
       copilotUsage: {totalNanoAiu: $n, tokenDetails: [
         {batchSize: 1000000, costPerBatch: ($pin * 1000000000), tokenCount: 0, tokenType: "input"},
         {batchSize: 1000000, costPerBatch: ($pout * 1000000000), tokenCount: $o, tokenType: "output"}]}}}}'
}

S1="11111111-1111-1111-1111-111111111111"
S2="22222222-2222-2222-2222-222222222222"
mkdir -p "$COPILOT_HOME/session-state/$S1" "$COPILOT_HOME/session-state/$S2"
{
  echo '{"type":"session.start","data":{"startTime":"2026-12-01T10:00:00.000Z"},"timestamp":"2026-12-01T10:00:00.000Z"}'
  usage 2026-12-01T10:05:00.000Z "$S1" u1 claude-opus-5.5 copilot 1000 600 300 50 1000000000 280 1400
  usage 2026-12-01T10:05:00.000Z "$S1" u1 claude-opus-5.5 copilot 1000 600 300 50 1000000000 280 1400
  echo '{"type":"tool.execution_complete","data":{"x":"session.usage_record"}}'
  usage 2026-12-01T11:10:00.000Z "$S1" u2 gpt-x copilot 2000 0 0 100 2000000000 140 700
  usage 2026-12-01T11:20:00.000Z "$S1" u3 gpt-cheap copilot 1000 0 0 1000 500000000 7 35
  usage 2026-12-01T11:30:00.000Z "$S1" u4 llama-local byok 500 0 0 500 0 0 0
  usage 2026-12-01T11:40:00.000Z "other-session" u5 gpt-x copilot 9999 0 0 9999 9000000000 140 700
  usage 2026-12-01T11:50:00.000Z "subagent-id" u6 claude-opus-5.5 copilot 1000 0 0 100 1000000000 280 1400 sub-agent
  usage 2026-12-01T11:55:00.000Z "$S1" u7 gpt-unknown copilot 1000 0 0 5 200000000 1 5
} >"$COPILOT_HOME/session-state/$S1/events.jsonl"
printf 'id: %s\ncwd: %s\n' "$S1" "/work/myproj" >"$COPILOT_HOME/session-state/$S1/workspace.yaml"
usage 2026-12-02T09:00:00.000Z "$S2" v1 llama-local byok 500 0 0 500 0 0 0 >"$COPILOT_HOME/session-state/$S2/events.jsonl"

# ── 1. usage lines ───────────────────────────────────────────────────────────
# shellcheck source=copilot/lib.sh
. "${REPO_DIR}/copilot/lib.sh"
export COP_TOKENCLIMATE_CACHE_DIR="$COPILOT_HOME/claude-carbon/tokenclimate"
TC_CALLS="$TMPROOT/tokenclimate-calls"
cop_tokenclimate_page() {
  printf '%s\n' "$1" >>"$TC_CALLS"
  [ "${TOKENCLIMATE_TEST_FAIL:-0}" = "1" ] && return 1
  case "$1" in
    gpt-6-2-sol)
      cop_tokenclimate_parse_page "${REPO_DIR}/tests/fixtures/tokenclimate/gpt-6-2-sol.html" "$1" "https://tokenclimate.com/en/models/$1" ;;
    gpt-x)
      jq -cn --arg s "$1" '{status:"ok",slug:$s,input:39,output:826,confidence:"low",version:"test-v1",updated:"2026-12-09",source_url:("https://tokenclimate.com/en/models/"+$s)}' ;;
    gpt-cheap)
      jq -cn --arg s "$1" '{status:"ok",slug:$s,input:10,output:100,confidence:"medium",version:"test-v1",updated:"2026-12-09",source_url:("https://tokenclimate.com/en/models/"+$s)}' ;;
    gpt-unknown)
      jq -cn --arg s "$1" '{status:"missing",slug:$s,source_url:("https://tokenclimate.com/en/models/"+$s)}' ;;
    *) return 1 ;;
  esac
}
eq "TokenClimate model slug mapping" "$(cop_model_slug gpt-6.2-sol)" "gpt-6-2-sol"
TC_PAGE="$(cop_tokenclimate_parse_page "${REPO_DIR}/tests/fixtures/tokenclimate/gpt-6-2-sol.html" gpt-6-2-sol https://tokenclimate.com/en/models/gpt-6-2-sol)"
eq "parsed TokenClimate input factor" "$(printf '%s' "$TC_PAGE" | jq -r '.input')" 108
eq "parsed TokenClimate output factor" "$(printf '%s' "$TC_PAGE" | jq -r '.output')" 649.6
eq "parsed TokenClimate version" "$(printf '%s' "$TC_PAGE" | jq -r '.version')" ecologits-0.12.0-2026-11
eq "parsed TokenClimate confidence" "$(printf '%s' "$TC_PAGE" | jq -r '.confidence')" low
TC_FETCHED="$(cop_tokenclimate_factor gpt-6.2-sol)"
eq "factor lookup uses page data" "$(printf '%s' "$TC_FETCHED" | jq -r '.input,.output' | tr '\n' '|')" "108|649.6|"
TC_CALL_COUNT="$(wc -l <"$TC_CALLS" | tr -d ' ')"
cop_tokenclimate_factor gpt-6.2-sol >/dev/null
eq "factor cache avoids repeated request" "$(wc -l <"$TC_CALLS" | tr -d ' ')" "$TC_CALL_COUNT"
COP_TOKENCLIMATE_TTL_SECONDS=0 TOKENCLIMATE_TEST_FAIL=1 cop_tokenclimate_factor gpt-6.2-sol >"$TMPROOT/stale.json"
eq "stale factor survives site failure" "$(jq -r '.output' "$TMPROOT/stale.json")" 649.6
UNKNOWN_FACTOR="$(cop_tokenclimate_factor gpt-unknown)"
eq "unlisted model has no factor" "$(printf '%s' "$UNKNOWN_FACTOR" | jq -r '.status')" missing
OFFLINE_FACTOR="$(TOKENCLIMATE_TEST_FAIL=1 cop_tokenclimate_factor gpt-offline)"
eq "no cache and site unavailable has no factor" "$(printf '%s' "$OFFLINE_FACTOR" | jq -r '.status')" unavailable
S3="33333333-3333-3333-3333-333333333333"
S3_FILE="$TMPROOT/cache-session.jsonl"
usage 2026-12-03T09:00:00.000Z "$S3" cache-test gpt-x copilot 1000 200 100 100 100000000 140 700 >"$S3_FILE"
U_CACHE="$(cop_session_usage "$S3" "$S3_FILE")"
near "TokenClimate cache-read factor applied" "$(printf '%s\n' "$U_CACHE" | awk -F'\t' '$1 == "R" && $2 == "gpt-x" { print $8 }')" 0.114424
U="$(cop_session_usage "$S1" "$(cop_events_file "$S1")")"
T_LINE="$(printf '%s\n' "$U" | grep '^T	')"
IFS="	" read -r _ T_IN T_CW _ T_CR T_OUT _ T_CO2 T_AIC <<<"$T_LINE"
# opus 0.117544 (78/1652, cache read at 0.08), gpt-x at 39/826,
# gpt-cheap at 10/100, llama (BYOK) and gpt-unknown at 0
near "total CO2 (subagent counted)" "$T_CO2" 0.631344
near "total AI credits" "$T_AIC" 4.7
eq "input + cache write (dup and fork copy left out)" "$T_IN" "$((400 + 2000 + 1000 + 500 + 1000 + 1000))"
eq "cache write" "$T_CW" 300
eq "cache read" "$T_CR" 600
eq "output" "$T_OUT" "$((50 + 100 + 1000 + 500 + 100 + 5))"
eq "calls counted" "$(cop_usage_field "$U" N 2)" 6
eq "per-model rows" "$(printf '%s\n' "$U" | grep -c '^R	')" 5
near "opus CO2" "$(printf '%s\n' "$U" | awk -F'\t' '$1 == "R" && $2 == "claude-opus-5.5" { print $8 }')" 0.360744
near "TokenClimate factor for gpt-x" "$(printf '%s\n' "$U" | awk -F'\t' '$1 == "R" && $2 == "gpt-x" { print $8 }')" 0.1606
near "BYOK call at 0 g" "$(printf '%s\n' "$U" | awk -F'\t' '$1 == "R" && $2 == "llama-local" { print $8 }')" 0
near "unmatched model contributes zero CO2" "$(printf '%s\n' "$U" | awk -F'\t' '$1 == "R" && $2 == "gpt-unknown" { print $8 }')" 0
eq "unmatched model marker" "$(printf '%s\n' "$U" | awk -F'\t' '$1 == "X" { print $2 }')" gpt-unknown
cc_parse_usage "$U"
eq "dominant model" "$CC_U_MODEL" "claude-opus-5.5"
eq "started at session.start" "$CC_U_FIRST_TS" "2026-12-01T10:00:00Z"
eq "hour rows" "$(printf '%s\n' "$U" | grep -c '^Y	')" 6

# ── 2. overrides, exclusion ─────────────────────────────────────────────────
jq '.model_aliases = {"gpt-cheap": "gpt-x"}' "$COP_COPILOT_FACTORS" >"$TMPROOT/cf.json"
U2="$(COP_COPILOT_FACTORS="$TMPROOT/cf.json" cop_session_usage "$S1" "$(cop_events_file "$S1")")"
near "alias resolves to registry factors" "$(printf '%s\n' "$U2" | awk -F'\t' '$1 == "R" && $2 == "gpt-cheap" { print $8 }')" 0.865
UB="$(cop_session_usage "$S2" "$(cop_events_file "$S2")")"
eq "BYOK-only session excluded" "$(cop_usage_field "$UB" E 2)" 1

# ── 3. persist ───────────────────────────────────────────────────────────────
cop_init_db
DB="$COP_DB"
eq "database under COPILOT_HOME" "$DB" "$COPILOT_HOME/claude-carbon/carbon.db"
GIT="$TMPROOT/repo"
git init -q -b feat-x "$GIT" 2>/dev/null || { git init -q "$GIT" && git -C "$GIT" checkout -q -b feat-x; }
jq -cn --arg s "$S1" --arg c "$GIT" '{sessionId: $s, cwd: $c}' | bash "$REPO_DIR/copilot/persist.sh"
eq "hook exit status" "$?" 0
ROW="$(sqlite3 "$DB" "SELECT project, git_branch, source, timed, excluded, printf('%.6f', co2_grams), printf('%.2f', cost_usd) FROM sessions WHERE session_id = '$S1';")"
eq "session row" "$ROW" "repo|feat-x|copilot|1|0|0.631344|4.70"
eq "models sum = row" "$(sqlite3 "$DB" "SELECT printf('%.6f', SUM(co2_grams)) || '|' || SUM(input_tokens) FROM session_models WHERE session_id = '$S1';")" "0.631344|5900"
eq "hours sum = row" "$(sqlite3 "$DB" "SELECT printf('%.6f', SUM(co2_grams)) FROM session_hours WHERE session_id = '$S1';")" "0.631344"
eq "missing factor metadata persisted" "$(sqlite3 "$DB" "SELECT model || '|' || confidence FROM copilot_missing_factors WHERE session_id = '$S1';")" "gpt-unknown|"
bash "$REPO_DIR/copilot/backfill.sh" --quiet
eq "backfill keeps the hook's project and branch" "$(sqlite3 "$DB" "SELECT project || '|' || git_branch FROM sessions WHERE session_id = '$S1';")" "repo|feat-x"
eq "excluded session stored" "$(sqlite3 "$DB" "SELECT excluded || '|' || co2_grams FROM sessions WHERE session_id = '$S2';")" "1|0.0"
sqlite3 "$DB" "UPDATE sessions SET frozen = 1, co2_grams = 42 WHERE session_id = '$S1';"
bash "$REPO_DIR/copilot/backfill.sh" --quiet
eq "frozen row untouched" "$(sqlite3 "$DB" "SELECT co2_grams FROM sessions WHERE session_id = '$S1';")" "42.0"
sqlite3 "$DB" "UPDATE sessions SET frozen = 0 WHERE session_id = '$S1';"
bash "$REPO_DIR/copilot/backfill.sh" --quiet

# ── 4. recompute ─────────────────────────────────────────────────────────────
CLAUDE_CARBON_DB="$DB" bash "$REPO_DIR/scripts/recompute.sh" --with-cost >/dev/null 2>&1
eq "recompute leaves Copilot rows" "$(sqlite3 "$DB" "SELECT printf('%.6f', co2_grams) || '|' || printf('%.2f', cost_usd) FROM sessions WHERE session_id = '$S1';")" "0.631344|4.70"

# ── 5. status line, report, PR report ────────────────────────────────────────
SL="$(jq -cn --arg s "$S1" '{session_id: $s}' | bash "$REPO_DIR/copilot/statusline.sh")"
has "status line" "$SL" "🌿 0.6gCO₂ · 4.70 AIC · no CO2 factor: gpt-unknown"
eq "status line segment" "$(jq -cn --arg s "$S1" '{session_id: $s}' | bash "$REPO_DIR/copilot/statusline.sh" --segment)" "0.6gCO₂ · 4.70 AIC · no CO2 factor: gpt-unknown"
eq "status line never fetches factors" "$(test -f "$COPILOT_HOME/curl-calls" && wc -l <"$COPILOT_HOME/curl-calls" || echo 0)" 0
REPORT="$(bash "$REPO_DIR/copilot/run.sh" report 2>&1)"
has "report title" "$REPORT" "claude-carbon report (Copilot CLI)"
has "report credits" "$REPORT" "Cost      : 4.70 AIC"
has "report missing-factor note" "$REPORT" "gpt-unknown"
PR="$(cd "$GIT" && bash "$REPO_DIR/copilot/run.sh" pr --dry-run 2>&1)"
has "PR marker" "$PR" "<!-- claude-carbon-dev-report-copilot -->"
has "PR title" "$PR" "**Copilot CLI carbon report**"
has "PR credits" "$PR" "| 4.70 AIC |"
has "PR missing-factor note" "$PR" "gpt-unknown"

# ── 6. setup / uninstall ─────────────────────────────────────────────────────
printf '{"statusLine":{"command":"echo mine","padding":2}}\n' >"$COPILOT_HOME/settings.json"
bash "$REPO_DIR/copilot/setup.sh" >/dev/null 2>&1
eq "another status line kept" "$(jq -r '.statusLine.command' "$COPILOT_HOME/settings.json")" "echo mine"
eq "hooks file" "$(jq -r '[.hooks.agentStop[0].bash, .hooks.PostToolUse[0].env.CLAUDE_CARBON_HOST] | join("|")' "$COPILOT_HOME/hooks/claude-carbon.json")" "${REPO_DIR}/copilot/persist.sh|copilot"
has "skill installed" "$(cat "$COPILOT_HOME/skills/carbon-report/SKILL.md")" "bash \"${REPO_DIR}/copilot/run.sh\" report"
bash "$REPO_DIR/copilot/setup.sh" --replace >/dev/null 2>&1
eq "--replace" "$(jq -r '.statusLine.command + "|" + (.statusLine.padding | tostring)' "$COPILOT_HOME/settings.json")" "${REPO_DIR}/copilot/statusline.sh|2"
bash "$REPO_DIR/copilot/setup.sh" --uninstall >/dev/null 2>&1
eq "uninstall: status line" "$(jq -c '.statusLine' "$COPILOT_HOME/settings.json")" '{"padding":2}'
eq "uninstall: hooks and skills" "$(ls -A "$COPILOT_HOME/hooks" "$COPILOT_HOME/skills" 2>/dev/null | grep -c -e '^claude-carbon.json$' -e '^carbon-')" 0
[ -f "$DB" ] && ok || ko "uninstall keeps the database"

# A clone path with a quote and a space stays one shell word (bash 3.2 included)
QDIR="$TMPROOT/it's a clone"
mkdir -p "$QDIR" && cp -R "$REPO_DIR/copilot" "$REPO_DIR/scripts" "$REPO_DIR/data" "$REPO_DIR/skills" "$REPO_DIR/templates" "$QDIR/"
bash "$QDIR/copilot/setup.sh" --replace >/dev/null 2>&1
SLCMD="$(jq -r '.statusLine.command' "$COPILOT_HOME/settings.json")"
eq "quoted status line runs" "$(jq -cn --arg s "$S1" '{session_id: $s}' | bash -c "$SLCMD --segment")" "0.6gCO₂ · 4.70 AIC · no CO2 factor: gpt-unknown"
bash "$QDIR/copilot/setup.sh" --uninstall >/dev/null 2>&1

echo "copilot tests: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
