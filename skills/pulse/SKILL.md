---
name: pulse
description: Open the Antigravity Pulse HUD in the side pane to monitor live conversation context window usage, prompt cache hit rate, and model quota. Use when the user asks to check quota, context usage, token count, or open the Pulse monitor.
---

# Antigravity Pulse

When the user asks to check their quota, context window usage, token count, or open the Pulse HUD, call the `open_pulse` tool on the `antigravity-pulse_pulse` MCP server.

- Calling `open_pulse` with `{}` opens or updates the minimalist **Pulse** HUD in the side pane (`aux_pane`), automatically tracking the active conversation's local transcript (`transcript.jsonl`) and official `agy usage --json` quota data.
- Pass `forceQuotaRefresh: true` only when the user explicitly asks to refresh their quota right now.
