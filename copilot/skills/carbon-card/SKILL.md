---
name: carbon-card
description: Generate shareable PNG cards of your GitHub Copilot CLI carbon footprint (CO2, AI credits, monthly bars, projects). Use when the user asks for a carbon card, a shareable image or a yearly recap of their Copilot sessions.
---

Run this command and present its output. Pass the user's period if they gave one (`--since YYYY-MM-DD`, `--until YYYY-MM-DD` exclusive, or `--all`):

```bash
bash "{{REPO_DIR}}/copilot/run.sh" card
```

The script prints a `Totals since ...` line, then the exported paths, and ends with `Done. <dir>/`. The cards are in `~/Downloads/claude-carbon-copilot/` (or `CLAUDE_CARBON_EXPORT_DIR`), and the folder has been opened in the file manager. Show the paths exactly as printed.

If its last line starts with `No PNG:`, no browser could draw the cards: the summary card was saved as an HTML page and opened in the browser instead, and a screenshot of it is the card. Say so, and that installing Google Chrome or Microsoft Edge gets PNGs next time. If it says `node is required`, tell the user the card needs Node.js (for example `brew install node`).

Never recompute or change the numbers. The cost figure is GitHub Copilot AI credits (AIC).
