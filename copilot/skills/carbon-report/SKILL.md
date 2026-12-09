---
name: carbon-report
description: Show the estimated CO2 footprint and AI credits of your GitHub Copilot CLI sessions (today, this year, all time, top sessions, by project). Use when the user asks about the carbon footprint, CO2 or emissions of their Copilot sessions.
---

Run this command and show its output to the user exactly as printed. Do not paraphrase or reformat it:

```bash
bash "{{REPO_DIR}}/copilot/run.sh" report
```

The figures are estimates from token counts (claude-carbon methodology: {{REPO_DIR}}/METHODOLOGY.md). "Cost" is GitHub Copilot AI credits (AIC), not dollars. Claude models use the Claude factors; other models use TokenClimate's published per-model factors. If a model page cannot provide a factor, its tokens and credits remain counted but its CO2 is 0, and the report identifies it. If the command says there is no database yet, tell the user to run `bash "{{REPO_DIR}}/copilot/setup.sh"`.
