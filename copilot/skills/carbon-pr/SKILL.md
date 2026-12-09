---
name: carbon-pr
description: Post the development carbon footprint (CO2, AI credits, tokens) of the current branch's GitHub Copilot CLI sessions as a sticky comment on its pull request. Use when the user asks for the carbon footprint of a PR or branch.
---

Run this command from the repository the PR belongs to, and present its output:

```bash
bash "{{REPO_DIR}}/copilot/run.sh" pr
```

It sums the local Copilot CLI sessions recorded on the current branch and posts (or updates) one comment on the branch's open PR through the user's own `gh` auth. Report its final line as printed and never recompute the numbers.

- `--dry-run` prints the comment and posts nothing. Prefer it when the user only wants to see the figures.
- `--pr <number>` reports that PR's own branch.
- `--summary [--since YYYY-MM-DD]` totals the reports already posted on the repository's merged PRs, and posts nothing.
- `--consent yes|never` records the user's answer when the repository asks for a report on every PR (`"env": {"CLAUDE_CARBON_PR": "1"}` in its `.claude/settings.json`). Never pass it unless the user typed that answer themselves in this conversation.

If it reports no sessions for the branch, say that nothing was posted, and that a session counts for the branch it was on when its last turn ended. If it reports no open PR, suggest pushing the branch and opening one first, or passing `--pr <number>`.
