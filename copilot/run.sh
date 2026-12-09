#!/usr/bin/env bash
# copilot/run.sh — entry point of the Copilot CLI skills: runs claude-carbon's report, card
# and PR report on the Copilot database (~/.copilot/claude-carbon/carbon.db), with Copilot's
# wording and AI credits in place of the API-price cost.
# Usage: run.sh report
#        run.sh card [--since YYYY-MM-DD] [--until YYYY-MM-DD] [--all] [--lang fr|en]
#        run.sh pr   [--dry-run] [--pr N] [--consent yes|never] [--summary [--since YYYY-MM-DD]]
#        run.sh backfill
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=copilot/lib.sh
. "${SCRIPT_DIR}/lib.sh"
export CLAUDE_CARBON_DIR="$COP_REPO_DIR"
export CLAUDE_CARBON_DB="$COP_DB"
# Cards land beside Claude Code's, in a folder of their own
export CLAUDE_CARBON_EXPORT_DIR="${CLAUDE_CARBON_EXPORT_DIR:-$(cc_downloads_dir)/claude-carbon-copilot}"

CMD="${1:-}"
[ $# -gt 0 ] && shift

cop_print_missing_note() {
  local missing
  missing="$(cop_missing_models)"
  [ -n "$missing" ] || return 0
  printf '\nNote: no TokenClimate CO2 factor is available for: %s. Their token counts are kept, but their CO2 is 0 until the registry factor is mapped or published.\n' \
    "$(printf '%s\n' "$missing" | awk 'NR > 1 { printf ", " } { printf "%s", $0 } END { print "" }')"
}

case "$CMD" in
  report|card|pr)
    if [ ! -f "$COP_DB" ]; then
      echo "No Copilot carbon database yet. Run: bash \"${COP_REPO_DIR}/copilot/setup.sh\"" >&2
      exit 1
    fi
    # Sessions still running are brought up to date first: the hooks write at the end of a turn
    bash "${SCRIPT_DIR}/backfill.sh" --quiet --recent
    ;;
esac

case "$CMD" in
  report)
    # The script of /carbon-report itself (skills/carbon-report/SKILL.md), so both tools
    # print the same report
    awk '/^```bash$/ { f = 1; next } /^```$/ { if (f) exit } f' "${COP_REPO_DIR}/skills/carbon-report/SKILL.md" | bash -s
    cop_print_missing_note
    ;;
  card)
    bash "${COP_REPO_DIR}/scripts/generate-report.sh" "$@"
    cop_print_missing_note
    ;;
  pr)
    bash "${COP_REPO_DIR}/scripts/generate-pr-report.sh" "$@"
    cop_print_missing_note
    ;;
  backfill) bash "${SCRIPT_DIR}/backfill.sh" "$@" ;;
  *)
    echo "Usage: run.sh report | card [options] | pr [options] | backfill" >&2
    exit 2
    ;;
esac
