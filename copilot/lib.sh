#!/usr/bin/env bash
# copilot/lib.sh — GitHub Copilot CLI adapter for claude-carbon.
#
# Copilot CLI keeps one event log per session, ~/.copilot/session-state/<id>/events.jsonl
# ($COPILOT_HOME/session-state when set). Every model call is a session.usage_record event
# with the model, its tokens (inputTokens includes the cache reads and writes), the
# provider, and its price and cost in AI credits (copilotUsage). Calls made by subagents
# are in the same log. This file turns that log into the usage lines the rest of
# claude-carbon reads (see cc_parse_usage, cc_session_models_sql and cc_session_hours_sql
# in scripts/portable-lib.sh), so the database, the reports, the card and the PR report
# work unchanged:
#   S <dominant model> <branch> <first ts> <last ts>
#   T <input+cache write> <cache write> 0 <cache read> <output> 0 <gCO2e> <AI credits>
#   R <model> <input+cache write> <cache write> 0 <cache read> <output> <gCO2e> <AI credits>
#   Y <YYYY-MM-DDTHH, UTC> <model> <input+cache write> <cache write> 0 <cache read> <output> <gCO2e> <AI credits>
#   E <1 when the dominant model is excluded, else 0>
#   N <number of calls counted>
# The cost columns carry AI credits, not dollars: the Copilot database is its own
# (~/.copilot/claude-carbon/carbon.db) and CLAUDE_CARBON_HOST=copilot labels them AIC.
#
# Sourced by copilot/persist.sh, copilot/statusline.sh, copilot/backfill.sh and copilot/setup.sh.

COP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COP_REPO_DIR="$(cd "${COP_LIB_DIR}/.." && pwd)"
# shellcheck source=scripts/portable-lib.sh
. "${COP_REPO_DIR}/scripts/portable-lib.sh"

# Every claude-carbon script keys its data folder off CLAUDE_CONFIG_DIR: pointed at the
# Copilot home, the database, the PR markers and the card state live in
# ~/.copilot/claude-carbon/, apart from Claude Code's.
COP_HOME="$(cc_path "${COPILOT_HOME:-${HOME}/.copilot}")"
export CLAUDE_CONFIG_DIR="${COP_CONFIG_DIR:-$COP_HOME}"
export CLAUDE_CARBON_HOST=copilot
COP_DATA_DIR="${CLAUDE_CONFIG_DIR}/claude-carbon"
COP_DB="$(cc_path "${CLAUDE_CARBON_DB:-${COP_DATA_DIR}/carbon.db}")"
COP_STATE_DIR="${COP_HOME}/session-state"
COP_FACTORS="${COP_REPO_DIR}/data/factors.json"
COP_PRICES="${COP_REPO_DIR}/data/prices.json"
COP_COPILOT_FACTORS="${COP_REPO_DIR}/data/copilot-factors.json"
# Bumped when Copilot accounting changes: backfill.sh rewrites older rows.
# shellcheck disable=SC2034 # read by the scripts that source this file
COP_METHODOLOGY_VERSION=3
# shellcheck source=copilot/factors.sh
. "${COP_LIB_DIR}/factors.sh"

# jq: the usage records of one session, deduplicated, each priced and converted at its own
# model. A subagent's calls are logged here under the subagent's own id (initiator
# "sub-agent") and are counted. Any other record whose accounting names another session is
# left out: a forked or imported session starts with a copy of its parent's events, which
# the parent already counts.
COP_JQ_USAGE='
def num: if type == "number" then . else 0 end;
def lc: if type == "string" then ascii_downcase else "" end;
def factors($f; $p; $registry; $exre):
  . as $u
  | ($u.model // "unknown") as $m
  | ($f.cache_read_factor // 0.08) as $crf
  | if (($u.provider.kind // "copilot") != "copilot")
       or ($exre != "" and ($m | test($exre; "i"))) then {fin: 0, fout: 0, crf: $crf, ex: 1, missing: 0}
    elif ($m | lc | test("claude")) then ($m | cc_params($f; $p)) | {fin, fout, crf, ex: 0, missing: 0}
    elif (($registry[($m | lc)].status // "") == "ok") then
      $registry[($m | lc)] as $r | {fin: $r.input, fout: $r.output, crf: $crf, ex: 0, missing: 0}
    else {fin: 0, fout: 0, crf: $crf, ex: 0, missing: 1}
    end;
def ts19: if type == "string" and length >= 19 then .[0:19] + "Z" else null end;
[ inputs | fromjson? | select(type == "object") ] as $ev
| ([ $ev[] | select(.type == "session.start") | .data.startTime | ts19 ] | first) as $start
| [ $ev[] | select(.type == "session.usage_record" and (.data.usage | type) == "object")
    | select((.data.usage.accounting.sourceSessionId // $sid) == $sid or .data.usage.initiator == "sub-agent")
    | { key: (.data.usage.accounting.usageId // (if .data.usage.accounting.sequence != null then "seq:" + (.data.usage.accounting.sequence | tostring) else null end) // .id),
        ts: (.timestamp | ts19), u: .data.usage } ]
| (reduce .[] as $r ({}; .[$r.key | tostring] = $r) | [ .[] ] | sort_by(.ts // "")) as $recs
| [ $recs[] | .u as $u | ($u | factors($f[0]; $p[0]; $registry; $exre)) as $x
    | ($u.cacheReadTokens | num) as $cr | ($u.cacheWriteTokens | num) as $cw
    | ([($u.inputTokens | num) - $cr - $cw, 0] | max) as $unc
    | ($u.outputTokens | num) as $out
    | { model: ($u.model // "unknown"), hour: ((.ts // $start // "") | .[0:13]), ex: $x.ex, missing: $x.missing,
        it: ($unc + $cw), cw: $cw, cr: $cr, out: $out,
        co2: ((($unc + $cw) * $x.fin + $cr * $x.fin * $x.crf + $out * $x.fout) / 1000000),
        aic: ((($u.copilotUsage.totalNanoAiu // 0) | num) / 1000000000), ts } ] as $rows
| if ($rows | length) == 0 then empty else
  ($rows | group_by(.model) | map({model: .[0].model, ex: .[0].ex, missing: (any(.[]; .missing == 1)), it: (map(.it) | add), cw: (map(.cw) | add),
      cr: (map(.cr) | add), out: (map(.out) | add), co2: (map(.co2) | add), aic: (map(.aic) | add),
      tok: (map(.it + .cr + .out) | add)})) as $models
  | ($models | sort_by(.co2, .tok) | last) as $dom
  | (["S", $dom.model, "", ($start // ($rows[0].ts // "")), ($rows | map(.ts // "") | max)] | @tsv),
    (["T", ($rows | map(.it) | add), ($rows | map(.cw) | add), 0, ($rows | map(.cr) | add), ($rows | map(.out) | add), 0,
      ($rows | map(.co2) | add), ($rows | map(.aic) | add)] | @tsv),
    ($models[] | ["R", .model, .it, .cw, 0, .cr, .out, .co2, .aic] | @tsv),
    ($models[] | select(.missing) | . as $m | $registry[($m.model | lc)] as $r
      | ["X", $m.model, ($r.source_url // ""), ($r.confidence // ""), ($r.version // "")] | @tsv),
    ($rows | map(select(.hour | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}$"))) | group_by([.hour, .model])[]
      | ["Y", .[0].hour, .[0].model, (map(.it) | add), (map(.cw) | add), 0, (map(.cr) | add), (map(.out) | add),
         (map(.co2) | add), (map(.aic) | add)] | @tsv),
    (["E", $dom.ex] | @tsv),
    (["N", ($rows | length)] | @tsv)
  end
'

# cop_events_file <session id>: the session's event log, nothing when there is none
cop_events_file() {
  local f="${COP_STATE_DIR}/$1/events.jsonl"
  [ -n "$1" ] && [ -f "$f" ] && printf '%s' "$f"
}

# cop_session_usage <session id> <events.jsonl>: the usage lines above, nothing when the
# session made no call. Only the start and usage lines are handed to jq: a long session's
# log is mostly tool output. CO2 and credits are printed in fixed point, never in the
# exponent form jq uses for small numbers, which the SQL writers would refuse.
cop_session_usage() {
  local sid="$1" file="$2" exre models model registry entry m
  [ -f "$file" ] || return 1
  exre="$(cc_exclude_regex "$COP_FACTORS")"
  registry='{}'
  models="$(LC_ALL=C grep -F '"type":"session.usage_record"' "$file" 2>/dev/null \
    | jq -Rr 'fromjson? | select(.type == "session.usage_record" and (.data.usage.provider.kind // "copilot") == "copilot") | .data.usage.model // empty' \
    | LC_ALL=C sort -u)"
  while IFS= read -r model; do
    [ -n "$model" ] || continue
    case "$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]')" in *claude*) continue ;; esac
    entry="$(cop_tokenclimate_factor "$model")" || entry='{"status":"unavailable"}'
    m="$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]')"
    registry="$(jq -cn --argjson o "$registry" --arg m "$m" --argjson f "$entry" '$o + {($m):$f}' 2>/dev/null)" || registry='{}'
  done <<EOF
$models
EOF
  LC_ALL=C grep -F -e '"type":"session.usage_record"' -e '"type":"session.start"' "$file" 2>/dev/null \
    | jq -R -n -r --arg sid "$sid" --arg exre "$exre" --argjson registry "$registry" \
        --slurpfile f "$COP_FACTORS" --slurpfile p "$COP_PRICES" \
        "${CC_JQ_MODEL_DEFS}${COP_JQ_USAGE}" 2>/dev/null \
    | tr -d '\r' \
    | LC_ALL=C awk -F'\t' -v OFS='\t' '
        $1 == "T" { $8 = sprintf("%.6f", $8); $9 = sprintf("%.6f", $9) }
        $1 == "R" { $8 = sprintf("%.6f", $8); $9 = sprintf("%.6f", $9) }
        $1 == "Y" { $9 = sprintf("%.6f", $9); $10 = sprintf("%.6f", $10) }
        { print }'
}

# cop_usage_field <usage> <tag> <column>: one column of the first line with that tag
cop_usage_field() {
  printf '%s\n' "$1" | LC_ALL=C awk -F'\t' -v t="$2" -v c="$3" '$1 == t { print $c; exit }'
}

# cop_missing_models: models whose session(s) have no TokenClimate factor in the Copilot DB
cop_missing_models() {
  [ -f "$COP_DB" ] || return 0
  sqlite3 -readonly -cmd ".timeout 1000" "$COP_DB" \
    "SELECT DISTINCT REPLACE(REPLACE(model, char(10), ' '), char(13), ' ') FROM copilot_missing_factors ORDER BY model;" 2>/dev/null || true
}

# cop_yaml_value <workspace.yaml> <key>: a top-level scalar of the session's metadata
cop_yaml_value() {
  [ -f "$1" ] || return 0
  LC_ALL=C awk -v k="$2" 'index($0, k ": ") == 1 { v = substr($0, length(k) + 3); gsub(/^["\047]|["\047]\r?$/, "", v); sub(/\r$/, "", v); print v; exit }' "$1" 2>/dev/null
}

# cop_init_db: the database and its schema (scripts/setup.sh's table, then the migrations)
cop_init_db() {
  mkdir -p "$(dirname "$COP_DB")" || return 1
  sqlite3 -cmd ".timeout 5000" "$COP_DB" "CREATE TABLE IF NOT EXISTS sessions (
  session_id TEXT PRIMARY KEY, project TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER,
  cache_read_tokens INTEGER DEFAULT 0, cache_creation_tokens INTEGER DEFAULT 0, cache_creation_1h_tokens INTEGER DEFAULT 0,
  output_context_sum INTEGER DEFAULT 0, cost_usd REAL, co2_grams REAL, started_at TEXT, ended_at TEXT,
  source TEXT DEFAULT 'live', methodology_version INTEGER DEFAULT 1, excluded INTEGER DEFAULT 0,
  git_branch TEXT DEFAULT '', frozen INTEGER DEFAULT 0);
CREATE INDEX IF NOT EXISTS idx_sessions_year ON sessions(started_at);" >/dev/null || return 1
  cc_ensure_schema "$COP_DB"
  sqlite3 -cmd ".timeout 5000" "$COP_DB" "CREATE TABLE IF NOT EXISTS copilot_missing_factors (
    session_id TEXT NOT NULL, model TEXT NOT NULL, source_url TEXT NOT NULL DEFAULT '',
    confidence TEXT NOT NULL DEFAULT '', version TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (session_id, model));" >/dev/null || return 1
}

# cop_missing_factors_sql <session id> <usage output> <condition>: replace the model list
# lacking a published factor. This separate table makes zero-factor model usage visible in
# reports without excluding its token counts from aggregates.
cop_missing_factors_sql() {
  local sid cond="${3:-1}" tag model source conf version
  sid="$(cc_sql_quote "$1")"
  printf 'DELETE FROM copilot_missing_factors WHERE session_id=%s AND (%s);\n' "$sid" "$cond"
  while IFS="$(printf '\t')" read -r tag model source conf version; do
    [ "$tag" = "X" ] || continue
    printf 'INSERT OR REPLACE INTO copilot_missing_factors (session_id, model, source_url, confidence, version) SELECT %s, %s, %s, %s, %s WHERE (%s);\n' \
      "$sid" "$(cc_sql_quote "$model")" "$(cc_sql_quote "$source")" "$(cc_sql_quote "$conf")" "$(cc_sql_quote "$version")" "$cond"
  done <<EOF
$2
EOF
}

# cop_persist <session id> [cwd] [branch]: reads the session's event log and writes its row,
# its per-model rows and its hour rows in one transaction. A frozen row is left as it is.
# Status 0 when written, 1 when there was nothing to write or the write failed.
cop_persist() {
  local sid="$1" cwd="${2:-}" branch="${3:-}" file="" usage="" project="" model="" ex="" first="" last="" cond="" yaml=""
  file="$(cop_events_file "$sid")" || return 1
  [ -f "$COP_DB" ] || return 1
  usage="$(cop_session_usage "$sid" "$file")" || return 1
  [ -n "$usage" ] || return 1
  cc_parse_usage "$usage"
  yaml="$(dirname "$file")/workspace.yaml"
  # What the live hook recorded (the folder and branch of the last turn) wins over the
  # session's metadata, which keeps the folder it started in and no branch
  if [ -z "$cwd" ] || [ -z "$branch" ]; then
    local prev_project="" prev_branch=""
    IFS="	" read -r prev_project prev_branch <<EOF
$(cc_sql -readonly -cmd ".timeout 2000" -separator "	" "$COP_DB" "SELECT COALESCE(project, ''), COALESCE(git_branch, '') FROM sessions WHERE session_id=$(cc_sql_quote "$sid");" 2>/dev/null)
EOF
    [ -n "$branch" ] || branch="$prev_branch"
    [ -n "$cwd" ] || [ -z "$prev_project" ] || project="$prev_project"
  fi
  [ -n "$cwd" ] || cwd="$(cop_yaml_value "$yaml" cwd)"
  [ -n "$branch" ] || branch="$(cop_yaml_value "$yaml" branch)"
  [ -n "$project" ] || project="$(basename "${cwd:-unknown}")"
  [ "$project" != "/" ] || project="unknown"
  model="$CC_U_MODEL"
  ex="$(cop_usage_field "$usage" E 2)"; case "$ex" in 1) ;; *) ex=0 ;; esac
  first="${CC_U_FIRST_TS:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  last="${CC_U_LAST_TS:-$first}"
  cond="NOT EXISTS (SELECT 1 FROM sessions WHERE session_id=$(cc_sql_quote "$sid") AND NOT (${CC_NOT_FROZEN}))"
  cc_sql_script "$COP_DB" "BEGIN IMMEDIATE;
$(cop_missing_factors_sql "$sid" "$usage" "$cond")
$(cc_session_models_sql "$sid" "$usage" "$cond")
$(cc_session_hours_sql "$sid" "$usage" "$cond")
INSERT OR REPLACE INTO sessions (session_id, project, model, input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens, cache_creation_1h_tokens, output_context_sum, cost_usd, co2_grams, started_at, ended_at, source, methodology_version, excluded, git_branch, agents_collected, replay_n, timed) SELECT $(cc_sql_quote "$sid"), $(cc_sql_quote "$project"), $(cc_sql_quote "$model"), ${CC_U_IN}, ${CC_U_OUT}, ${CC_U_CR}, ${CC_U_CW}, 0, 0, ${CC_U_COST}, ${CC_U_CO2}, $(cc_sql_quote "$first"), $(cc_sql_quote "$last"), 'copilot', ${COP_METHODOLOGY_VERSION}, ${ex}, $(cc_sql_quote "$branch"), ${CC_AGENTS_COLLECTED}, 0, ${CC_U_TIMED} WHERE ${cond};
COMMIT;" >/dev/null 2>&1
}

# cop_fmt_co2 <grams>: "0.4gCO₂", "12gCO₂", "1.2kgCO₂", as the Claude Code status line prints
cop_fmt_co2() {
  LC_ALL=C awk -v g="$1" 'BEGIN {
    if (g >= 1000) printf "%.1fkgCO₂", g / 1000
    else if (g >= 10) printf "%.0fgCO₂", g
    else printf "%.1fgCO₂", g }'
}

# cop_fmt_aic <credits>: "0.42 AIC", "12.3 AIC", "1,234 AIC"
cop_fmt_aic() {
  LC_ALL=C awk -v a="$1" 'BEGIN {
    if (a >= 1000) printf "%.0f AIC", a
    else if (a >= 10) printf "%.1f AIC", a
    else printf "%.2f AIC", a }'
}
