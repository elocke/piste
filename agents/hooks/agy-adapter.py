"""agy-adapter: runs one of piste's Claude-shaped PreToolUse hooks for agy.

    agy-adapter.py <hook command> [args...]

agy (Antigravity CLI) calls hooks from ~/.gemini/config/hooks.json with a
camelCase event on stdin and reads a different answer than Claude Code and
Codex do. This adapter sits between agy and the shared hook scripts
(piste-guard.py, rtk-rewrite.sh), so they stay one implementation:

  in   {"toolCall": {"name": "run_command", "args": {"CommandLine": ...}}, "cwd": ...}
       becomes {"tool_name": "Bash", "tool_input": {"command": ...}, "cwd": ...}
       (file tools: Read / Edit / Write with file_path; grep_search: Grep,
       once per glob of its Includes list). run_command's own Cwd, when it
       has one, is the cwd the hook sees; else the session's.
       Any other tool is no opinion; the hook is not run.
  out  a Claude "deny" (hookSpecificOutput.permissionDecision) becomes
       {"decision": "deny", "reason": ...}; "ask" likewise. A rewrite
       (updatedInput.command) becomes {"overwrite": {"CommandLine": ...}} with no
       decision, so agy still applies its own permission flow to the new command
       (an explicit "allow" would skip it). Anything else is {}.

No opinion is `{}`, exit 0. agy fails open for a user hook that errors, exits
non-zero or prints something unreadable, so a deny must be exit 0 with JSON:
the adapter always exits 0 and prints a note on stderr when it cannot do its job
(then the call goes ahead: fail open is agy's contract for user hooks, a known
gap documented in docs/agents-and-mcp.md).

Stdlib only.
"""

import json
import subprocess
import sys

# agy tool name -> (Claude tool name, {Claude tool_input key: agy args keys, first present wins}).
# The file tools' names differ between agy builds (read_file / view_file,
# write_file / write_to_file, edit_file / replace_file_content ...), so all are listed.
TOOLS = {
    "run_command": ("Bash", {"command": ("CommandLine",)}),
    "read_file": ("Read", {"file_path": ("Path", "AbsolutePath", "TargetFile")}),
    "view_file": ("Read", {"file_path": ("AbsolutePath", "Path", "TargetFile")}),
    "write_file": ("Write", {"file_path": ("Path", "TargetFile", "AbsolutePath")}),
    "write_to_file": ("Write", {"file_path": ("TargetFile", "Path", "AbsolutePath")}),
    "create_file": ("Write", {"file_path": ("Path", "TargetFile", "AbsolutePath")}),
    "edit_file": ("Edit", {"file_path": ("Path", "TargetFile", "AbsolutePath")}),
    "replace_file_content": ("Edit", {"file_path": ("TargetFile", "Path", "AbsolutePath")}),
    "multi_replace_file_content": ("MultiEdit", {"file_path": ("TargetFile", "Path", "AbsolutePath")}),
    "grep_search": ("Grep", {"path": ("SearchPath", "Path"), "glob": ("Includes",)}),
}


def note(msg):
    print(f"agy-adapter: {msg}", file=sys.stderr)


def to_claude(event):
    """The Claude-shaped events for an agy PreToolUse event ([] for none).

    Usually one. grep_search's Includes is a list of globs, and the guard
    reads one glob: each becomes its own event, so a ".env" anywhere in the
    list is seen."""
    call = event.get("toolCall")
    if not isinstance(call, dict):
        return []
    spec = TOOLS.get(call.get("name"))
    args = call.get("args")
    if spec is None or not isinstance(args, dict):
        return []
    tool, keys = spec
    tool_input = {}
    many = None
    for out_key, in_keys in keys.items():
        for k in in_keys:
            v = args.get(k)
            if isinstance(v, str):
                tool_input[out_key] = v
                break
            if isinstance(v, list) and v and all(isinstance(x, str) for x in v):
                many = (out_key, v)
                break
    if tool == "Bash" and "command" not in tool_input:
        return []
    cwd = args.get("Cwd") if tool == "Bash" and isinstance(args.get("Cwd"), str) and args["Cwd"] else event.get("cwd")
    base = {"tool_name": tool, "tool_input": tool_input}
    if isinstance(cwd, str):
        base["cwd"] = cwd
    if many is None:
        return [base]
    key, values = many
    return [dict(base, tool_input=dict(tool_input, **{key: v})) for v in values]


def to_agy(answer, claude):
    """agy's answer for the Claude-shaped hook output (a dict)."""
    spec = answer.get("hookSpecificOutput")
    if not isinstance(spec, dict):
        return {}
    decision = spec.get("permissionDecision")
    if decision in ("deny", "ask"):
        return {"decision": decision, "reason": str(spec.get("permissionDecisionReason") or "")}
    updated = spec.get("updatedInput")
    if isinstance(updated, dict) and claude["tool_name"] == "Bash":
        cmd = updated.get("command")
        if isinstance(cmd, str) and cmd and cmd != claude["tool_input"]["command"]:
            return {"overwrite": {"CommandLine": cmd}}
    return {}


def run(child, claude):
    try:
        r = subprocess.run(child, input=json.dumps(claude), capture_output=True, text=True, timeout=300)
    except (OSError, subprocess.SubprocessError) as err:
        note(f"cannot run {child[0]}: {err}")
        return {}
    if r.returncode != 0:
        note(f"{child[0]} exited {r.returncode}: {r.stderr.strip()[:200]}")
        return {}
    if r.stderr.strip():
        sys.stderr.write(r.stderr)
    text = r.stdout.strip()
    if not text:
        return {}
    try:
        answer = json.loads(text)
    except ValueError:
        note(f"{child[0]} printed something that is not JSON")
        return {}
    return answer if isinstance(answer, dict) else {}


def main():
    child = sys.argv[1:]
    if not child:
        note("usage: agy-adapter.py <hook command> [args...]")
        print("{}")
        return 0
    try:
        event = json.loads(sys.stdin.read())
    except ValueError:
        note("stdin is not JSON; no opinion")
        print("{}")
        return 0
    # One answer for all the events: the first deny, else the first ask, else
    # the last answer (a rewrite comes only from run_command, a single event).
    result, asked = {}, None
    for claude in to_claude(event) if isinstance(event, dict) else []:
        result = to_agy(run(child, claude), claude)
        if result.get("decision") == "deny":
            break
        if result.get("decision") == "ask" and asked is None:
            asked = result
    if result.get("decision") != "deny" and asked is not None:
        result = asked
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
