#!/usr/bin/env bash
# copilot/setup.sh — wires claude-carbon into GitHub Copilot CLI (user level):
#   1. checks jq, sqlite3 and curl (TokenClimate factor lookups)
#   2. creates ~/.copilot/claude-carbon/carbon.db and records the sessions on disk
#   3. sets the status line in ~/.copilot/settings.json (statusLine.command), unless another
#      one is set: --replace takes its place (the old settings are backed up first)
#   4. writes the hooks file ~/.copilot/hooks/claude-carbon.json: agentStop and sessionEnd
#      record each session, PostToolUse on bash runs the PR report hook
#   5. installs the skills carbon-report, carbon-card and carbon-pr in ~/.copilot/skills/
# Usage: setup.sh [--replace] | --uninstall [--purge]
#   --uninstall  removes the status line, the hooks file and the skills it installed
#   --purge      with --uninstall, deletes the database too
# Restart Copilot CLI afterwards. Nothing is written outside $COPILOT_HOME (~/.copilot).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=copilot/lib.sh
. "${SCRIPT_DIR}/lib.sh"

REPLACE=0
UNINSTALL=0
PURGE=0
for ARG in "$@"; do
  case "$ARG" in
    --replace) REPLACE=1 ;;
    --uninstall) UNINSTALL=1 ;;
    --purge) PURGE=1 ;;
    *) echo "Usage: setup.sh [--replace] | --uninstall [--purge]" >&2; exit 2 ;;
  esac
done

SETTINGS="${COP_HOME}/settings.json"
HOOKS_DIR="${COP_HOME}/hooks"
HOOKS_FILE="${HOOKS_DIR}/claude-carbon.json"
SKILLS_DIR="${COP_HOME}/skills"
SKILLS=(carbon-report carbon-card carbon-pr)
STATUSLINE="${SCRIPT_DIR}/statusline.sh"

# A path as one shell word: as is when it needs no quoting, in single quotes otherwise
shell_word() {
  case "$1" in
    *[!A-Za-z0-9_./~-]*) jq -rn --arg s "$1" '$s | @sh' ;;
    *) printf '%s' "$1" ;;
  esac
}

# is_ours <statusLine.command>: the status line of this adapter, from any clone
is_ours() { case "$1" in *copilot/statusline.sh*) return 0 ;; *) return 1 ;; esac; }

# settings_write <jq program> [args…]: ~/.copilot/settings.json rewritten through jq,
# atomically, after a backup of the version before claude-carbon first touched it
settings_write() {
  local prog="$1" tmp
  shift
  mkdir -p "$COP_HOME"
  [ -f "$SETTINGS" ] || printf '{}\n' >"$SETTINGS"
  if ! jq -e 'type == "object"' "$SETTINGS" >/dev/null 2>&1; then
    echo "Error: ${SETTINGS} is not plain JSON; edit it by hand (statusLine.command: ${STATUSLINE})." >&2
    return 1
  fi
  [ -f "${SETTINGS}.claude-carbon.bak" ] || cp "$SETTINGS" "${SETTINGS}.claude-carbon.bak"
  tmp="${SETTINGS}.tmp.$$"
  jq "$@" "$prog" "$SETTINGS" >"$tmp" && mv -f "$tmp" "$SETTINGS" || { rm -f "$tmp"; return 1; }
}

CURRENT_SL=""
[ -f "$SETTINGS" ] && CURRENT_SL="$(jq -r '.statusLine.command // ""' "$SETTINGS" 2>/dev/null || true)"

# ── Uninstall ───────────────────────────────────────────────────────────────
if [ "$UNINSTALL" = "1" ]; then
  echo "🌿 claude-carbon for Copilot CLI: uninstall"
  if is_ours "$CURRENT_SL"; then
    settings_write 'del(.statusLine.command, .statusLine.type) | if .statusLine == {} then del(.statusLine) else . end'
    echo "  status line removed from ${SETTINGS}"
  fi
  rm -f "$HOOKS_FILE" && echo "  hooks removed (${HOOKS_FILE})"
  for S in "${SKILLS[@]}"; do
    if grep -q '/copilot/run.sh' "${SKILLS_DIR}/${S}/SKILL.md" 2>/dev/null; then
      rm -rf "${SKILLS_DIR:?}/${S}" && echo "  skill /${S} removed"
    fi
  done
  if [ "$PURGE" = "1" ]; then
    rm -rf "${COP_DATA_DIR:?}" && echo "  database removed (${COP_DATA_DIR})"
  else
    echo "  database kept: ${COP_DB} (--purge deletes it)"
  fi
  echo "Restart Copilot CLI to finish."
  exit 0
fi

# ── Install ─────────────────────────────────────────────────────────────────
echo "🌿 claude-carbon for Copilot CLI: setup"
echo "─────────────────────────────"
for CMD in jq sqlite3 curl; do
  if ! command -v "$CMD" >/dev/null 2>&1; then
    echo "ERROR: $CMD is not installed. Install with: $(cc_install_hint "$CMD")" >&2
    exit 1
  fi
done
echo "  jq, sqlite3, curl: OK"
command -v node >/dev/null 2>&1 || echo "  note: node not found; /carbon-card needs Node.js (the report and the status line do not)"

chmod +x "${SCRIPT_DIR}"/*.sh "${COP_REPO_DIR}/scripts/pr-hook.sh" "${COP_REPO_DIR}/scripts/pr-flush.sh" 2>/dev/null || true

# 2. Database and history
cop_init_db
bash "${SCRIPT_DIR}/backfill.sh" | sed 's/^/  /'

# 3. Status line
if [ -n "$CURRENT_SL" ] && ! is_ours "$CURRENT_SL" && [ "$REPLACE" = "0" ]; then
  echo "  status line: left as it is (${CURRENT_SL})."
  echo "    To replace it: setup.sh --replace. To add the CO2 to it, have it print the output of:"
  echo "    $(shell_word "$STATUSLINE") --segment   (same JSON on stdin)"
else
  settings_write '.statusLine = ((.statusLine // {}) + {type: "command", command: $cmd})' --arg cmd "$(shell_word "$STATUSLINE")"
  echo "  status line: set in ${SETTINGS}"
fi

# 4. Hooks
mkdir -p "$HOOKS_DIR"
PERSIST_CMD="$(shell_word "${SCRIPT_DIR}/persist.sh")"
PR_CMD="$(shell_word "${COP_REPO_DIR}/scripts/pr-hook.sh")"
jq -n --arg persist "$PERSIST_CMD" --arg pr "$PR_CMD" --arg cfg "$CLAUDE_CONFIG_DIR" '{
  version: 1,
  hooks: {
    agentStop: [ { type: "command", bash: $persist, timeoutSec: 30 } ],
    sessionEnd: [ { type: "command", bash: $persist, timeoutSec: 30 } ],
    PostToolUse: [ { type: "command", bash: $pr, matcher: "bash", timeoutSec: 15,
                     env: { CLAUDE_CONFIG_DIR: $cfg, CLAUDE_CARBON_HOST: "copilot" } } ]
  }
}' >"${HOOKS_FILE}.tmp.$$" && mv -f "${HOOKS_FILE}.tmp.$$" "$HOOKS_FILE"
echo "  hooks: ${HOOKS_FILE}"

# 5. Skills
for S in "${SKILLS[@]}"; do
  DEST="${SKILLS_DIR}/${S}"
  if [ -f "${DEST}/SKILL.md" ] && ! grep -q '/copilot/run.sh' "${DEST}/SKILL.md" 2>/dev/null; then
    echo "  skill /${S}: another skill of that name exists, left as it is"
    continue
  fi
  mkdir -p "$DEST"
  REPO_ESC="$(printf '%s' "$COP_REPO_DIR" | sed 's/[&|\\]/\\&/g')"
  sed "s|{{REPO_DIR}}|${REPO_ESC}|g" "${SCRIPT_DIR}/skills/${S}/SKILL.md" >"${DEST}/SKILL.md"
  echo "  skill /${S}: installed"
done

# Summary
echo ""
echo "─────────────────────────────"
SUMMARY="$(cc_sql "$COP_DB" "SELECT COUNT(*), COALESCE(SUM(co2_grams), 0), COALESCE(SUM(cost_usd), 0) FROM sessions WHERE COALESCE(excluded, 0) = 0;")"
IFS='|' read -r N G A <<<"$SUMMARY"
echo "  Sessions recorded : ${N}"
echo "  Estimated CO2     : $(cop_fmt_co2 "$G")"
echo "  AI credits        : $(cop_fmt_aic "$A")"
echo ""
echo "Restart Copilot CLI: the status line shows each session's CO2 and AI credits."
echo "Then try /carbon-report, /carbon-card and /carbon-pr."
