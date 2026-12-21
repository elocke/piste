#!/usr/bin/env bash
# role-guard: the role-level guard a rendered role carries (agents/agents/*.md,
# lib/agents.nix renderRole). A PreToolUse Bash hook:
#
#   role-guard.sh writer|read-only <role name>
#
#   writer     a role that writes (writes: true): blocks push, PR actions,
#              deploys and switches, which belong to the caller
#   read-only  a role that doesn't (writes: false): also blocks the common
#              write forms (redirects to files, tee, sed -i, rm/mv/cp, git
#              writes, applies); Bash stays open for tests and greps
#
# Reads a Claude-shaped event ({"tool_name": "Bash", "tool_input": {"command":
# ...}}) and answers a block as Claude's JSON deny on stdout, exit 0. Claude
# Code runs it as the agent's own hook; agy runs it through agy-adapter.py
# (the role's own hooks.json), which turns the same answer into agy's. Anything
# else (no jq, not a Bash event) is no opinion. An accident guard, not a sandbox.
set -u

kind=${1:-}
role=${2:-role}

case $kind in
  writer)
    pattern='(git [^|;&]*push|git [^|;&]*--no-verify|git [^|;&]*reset --hard|git [^|;&]*(checkout|switch) [^|;&]*(main|master)( |$)|gh pr (create|merge|close|review|comment)|terraform [^|;&]*(apply|destroy)|tofu [^|;&]*(apply|destroy)|kubectl [^|;&]*(apply|delete|patch|scale|edit|create|replace) |helm [^|;&]*(install|upgrade|uninstall|rollback)|piste [^|;&]*switch|darwin-rebuild [^|;&]*switch|nixos-rebuild [^|;&]*switch)'
    reason="Blocked for $role: push, PR actions, deploys, or switches belong to the caller."
    ;;
  read-only)
    pattern='(>>?[ ]*[^&| >]|(^|[ ;&|(])(tee|rm|mv|cp|dd|truncate|chmod|chown|ln|mkdir|touch|install)( |$)|sed [^|;&]*-i|perl [^|;&]*-[a-z]*i|git( -C [^ ]+| --no-pager)* (commit|push|reset|checkout|switch|restore|rebase|merge|cherry-pick|stash|clean|tag|am|apply|branch -[dDmM]|worktree (add|remove))( |$)|gh (pr|issue) (create|merge|close|comment|review|edit)|gh api [^|;&]*(-X|--method)[ =]*(POST|PUT|PATCH|DELETE)|terraform [^|;&]*(apply|destroy|import|state)|tofu [^|;&]*(apply|destroy)|kubectl [^|;&]*(apply|delete|patch|scale|edit|create|replace|annotate|label) |helm [^|;&]*(install|upgrade|uninstall|rollback)|(piste|darwin-rebuild|nixos-rebuild) [^|;&]*switch)'
    reason="Blocked for $role: it is read-only. Report the finding instead of changing anything."
    ;;
  *)
    echo "role-guard: unknown guard kind '$kind' (writer or read-only)" >&2
    exit 1
    ;;
esac

command -v jq >/dev/null 2>&1 || exit 0
cmd=$(jq -r 'if .tool_name == "Bash" then .tool_input.command // "" else "" end' 2>/dev/null) || exit 0
[ -n "$cmd" ] || exit 0

if [ "$kind" = read-only ]; then
  # Redirects to /dev/null and fd duplications are not writes.
  cmd=$(printf '%s\n' "$cmd" | sed -E 's#[0-9]*>>?[ ]*/dev/null##g; s#[0-9]*>&[0-9]##g')
fi

if printf '%s\n' "$cmd" | grep -qE "$pattern"; then
  jq -cn --arg r "$reason" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
fi
exit 0
