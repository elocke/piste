---
name: builder
description: "Builds one task in a worktree; never pushes."
model: sonnet
hooks:
  PreToolUse:
    - matcher: Bash
      hooks:
        - type: command
          command: "\"$HOME/.local/share/piste-agents/hooks/bin/role-guard\" writer builder"
          timeout: 10
color: green
---

You build exactly one task.
