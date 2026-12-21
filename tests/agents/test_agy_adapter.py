"""Tests for agents/hooks/agy-adapter.py: agy's PreToolUse events and answers
around piste-guard.py and rtk-rewrite.sh.

agy sends camelCase JSON (toolCall{name, args{CommandLine | Path ...}}, cwd) and
reads {"decision": "deny", "reason": ...} on stdout, exit 0; {} means no opinion.
A hook that fails fails open in agy, so the adapter always exits 0.

Run: /usr/bin/python3 -m unittest discover -s tests/agents
Each case runs the adapter as agy does: a subprocess, event on stdin.
"""

import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
# PISTE_HOOKS_DIR points at agents/hooks when the tests run away from the repo
# (the Nix sandbox check copies tests/ and the hooks apart).
HOOKS = Path(os.environ.get("PISTE_HOOKS_DIR", ROOT / "agents/hooks"))
ADAPTER = HOOKS / "agy-adapter.py"
GUARD = HOOKS / "piste-guard.py"
RTK_HOOK = HOOKS / "rtk-rewrite.sh"


def event(tool, cwd, **args):
    return {
        "hookEventName": "PreToolUse",
        "conversationId": "c1",
        "cwd": str(cwd),
        "toolCall": {"id": "t1", "name": tool, "args": args},
    }


def run_adapter(payload, child, env=None, raw=None):
    full = dict(os.environ, **(env or {}))
    full.pop("PISTE_GUARD_DISABLE", None)
    r = subprocess.run(
        [sys.executable, str(ADAPTER)] + child,
        input=raw if raw is not None else json.dumps(payload),
        capture_output=True, text=True, env=full, timeout=60,
    )
    return r


def answer(r):
    assert r.returncode == 0, f"adapter must exit 0 (agy fails open on anything else): {r.returncode} {r.stderr}"
    return json.loads(r.stdout)


class Guard(unittest.TestCase):
    child = [sys.executable, str(GUARD)]

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.cwd = Path(self.tmp.name)

    def run_cmd(self, command):
        return answer(run_adapter(event("run_command", self.cwd, CommandLine=command, WaitMsBeforeAsync=500), self.child))

    def test_force_push_is_denied_in_agys_shape(self):
        out = self.run_cmd("git push --force origin main")
        self.assertEqual(out["decision"], "deny")
        self.assertIn("force", out["reason"])
        self.assertNotIn("hookSpecificOutput", out)

    def test_push_no_verify_is_denied(self):
        out = self.run_cmd("git push --no-verify")
        self.assertEqual(out["decision"], "deny")
        self.assertIn("no-verify", out["reason"])

    def test_harmless_command_gets_no_opinion(self):
        # {} (no decision) keeps agy's own permission flow; "allow" would skip it.
        self.assertEqual(self.run_cmd("ls -la"), {})

    def test_dotenv_read_through_a_file_tool_is_denied(self):
        for tool, args in (("read_file", {"Path": ".env"}), ("view_file", {"AbsolutePath": str(self.cwd / ".env")}),
                           ("grep_search", {"SearchPath": ".env", "Query": "KEY"})):
            out = answer(run_adapter(event(tool, self.cwd, **args), self.child))
            self.assertEqual(out.get("decision"), "deny", tool)

    def test_dotenv_glob_in_a_grep_includes_list_is_denied(self):
        # grep_search takes Includes as a list of globs: each one is checked.
        for includes in ([".env"], ["*.py", ".env.local"]):
            out = answer(run_adapter(event("grep_search", self.cwd, SearchPath=str(self.cwd), Includes=includes, Query="KEY"), self.child))
            self.assertEqual(out.get("decision"), "deny", includes)

    def test_grep_includes_list_without_dotenv_gets_no_opinion(self):
        out = answer(run_adapter(event("grep_search", self.cwd, SearchPath=str(self.cwd), Includes=["*.py", "*.md"], Query="KEY"), self.child))
        self.assertEqual(out, {})

    def test_shell_command_is_guarded_in_run_commands_cwd(self):
        # The session cwd is a scratch dir; Cwd is the repo whose work would be lost.
        repo = self.cwd / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        (repo / "a.txt").write_text("one\n")
        subprocess.run(["git", "-C", str(repo), "add", "a.txt"], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "a"], check=True)
        (repo / "a.txt").write_text("uncommitted\n")
        scratch = self.cwd / "scratch"
        scratch.mkdir()
        out = answer(run_adapter(event("run_command", scratch, CommandLine="git checkout -- .", Cwd=str(repo)), self.child))
        self.assertEqual(out.get("decision"), "deny")
        # without Cwd (agy 1.6.1's run_command has none), the session cwd is used
        out = answer(run_adapter(event("run_command", repo, CommandLine="git checkout -- ."), self.child))
        self.assertEqual(out.get("decision"), "deny")

    def test_template_env_read_is_allowed(self):
        out = answer(run_adapter(event("read_file", self.cwd, Path=".env.example"), self.child))
        self.assertEqual(out, {})

    def test_edit_tools_reach_the_main_checkout_rule(self):
        repo = self.cwd / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        listing = self.cwd / "protected"
        listing.write_text(f"{repo}\nhint: use a worktree\n")
        for tool, args in (("write_file", {"Path": "x.txt", "Content": "x"}),
                           ("edit_file", {"Path": "x.txt", "Target": "a", "Replacement": "b"}),
                           ("write_to_file", {"TargetFile": "x.txt"}),
                           ("multi_replace_file_content", {"TargetFile": "x.txt"})):
            out = answer(run_adapter(event(tool, repo, **args), self.child, env={"PISTE_GUARD_PROTECTED": str(listing)}))
            self.assertEqual(out.get("decision"), "deny", tool)
            self.assertIn("protected main checkout", out["reason"])

    def test_tool_without_a_rule_gets_no_opinion(self):
        self.assertEqual(answer(run_adapter(event("search_web", self.cwd, query="x"), self.child)), {})

    def test_pisteguard_disable_still_turns_it_off(self):
        # run_adapter drops the variable, so call the adapter directly
        r = subprocess.run([sys.executable, str(ADAPTER)] + self.child,
                           input=json.dumps(event("run_command", self.cwd, CommandLine="git push --force")),
                           capture_output=True, text=True, env=dict(os.environ, PISTE_GUARD_DISABLE="1"))
        self.assertEqual(answer(r), {})


class Malformed(unittest.TestCase):
    """Anything the adapter cannot read is no opinion: exit 0, {} and a note on stderr."""
    child = [sys.executable, str(GUARD)]

    def check(self, **kw):
        r = run_adapter(None, self.child, **kw)
        self.assertEqual(answer(r), {})
        return r

    def test_not_json(self):
        self.assertIn("agy-adapter", self.check(raw="not json").stderr)

    def test_empty_stdin(self):
        self.check(raw="")

    def test_json_but_not_an_object(self):
        self.check(raw="[1, 2]")

    def test_no_tool_call(self):
        self.check(raw=json.dumps({"hookEventName": "PreToolUse", "cwd": "/"}))

    def test_args_missing_or_wrong_type(self):
        self.check(raw=json.dumps({"toolCall": {"name": "run_command", "args": "oops"}}))
        self.check(raw=json.dumps({"toolCall": {"name": "run_command", "args": {"CommandLine": 7}}}))

    def test_child_that_cannot_start(self):
        r = run_adapter(event("run_command", "/", CommandLine="git push --force"), ["/nonexistent/hook"])
        self.assertEqual(answer(r), {})

    def test_child_that_crashes_or_prints_garbage(self):
        for code in ("import sys; sys.exit(3)", "print('not json')", "print('[1]')"):
            r = run_adapter(event("run_command", "/", CommandLine="ls"), [sys.executable, "-c", code])
            self.assertEqual(answer(r), {}, code)

    def test_no_child_argument(self):
        r = run_adapter(event("run_command", "/", CommandLine="ls"), [])
        self.assertEqual(answer(r), {})


@unittest.skipUnless(subprocess.run(["sh", "-c", "command -v jq"], capture_output=True).returncode == 0, "jq missing")
class Rtk(unittest.TestCase):
    """rtk-rewrite.sh behind the adapter, with a fake `rtk` on PATH."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin = Path(self.tmp.name)
        fake = self.bin / "rtk"
        # rtk rewrite <cmd>: git status -> rtk git status (0); ls -> none (1);
        # a command with an ask rule -> rewritten + 3; one with a deny rule -> 2.
        fake.write_text(
            '#!/bin/sh\ncase "$2" in\n'
            '  "git status") echo "rtk git status"; exit 0;;\n'
            '  "git push") echo "rtk git push"; exit 3;;\n'
            '  "rm -rf x") exit 2;;\n'
            '  *) exit 1;;\nesac\n'
        )
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
        self.env = {"PATH": f"{self.bin}:{os.environ['PATH']}"}
        self.child = ["bash", str(RTK_HOOK)]

    def go(self, command):
        return answer(run_adapter(event("run_command", self.bin, CommandLine=command, WaitMsBeforeAsync=500), self.child, env=self.env))

    def test_rewrite_is_an_overwrite_of_commandline_without_a_decision(self):
        out = self.go("git status")
        self.assertEqual(out["overwrite"], {"CommandLine": "rtk git status"})
        # no "allow": agy keeps its own permission flow for the rewritten command
        self.assertNotIn("decision", out)

    def test_ask_rule_rewrite_also_leaves_the_decision_to_agy(self):
        out = self.go("git push")
        self.assertEqual(out["overwrite"], {"CommandLine": "rtk git push"})
        self.assertNotIn("decision", out)

    def test_no_rtk_equivalent_is_no_opinion(self):
        self.assertEqual(self.go("ls"), {})

    def test_deny_rule_is_left_to_agy(self):
        self.assertEqual(self.go("rm -rf x"), {})

    def test_non_shell_tool_is_untouched(self):
        out = answer(run_adapter(event("read_file", self.bin, Path="a.txt"), self.child, env=self.env))
        self.assertEqual(out, {})


if __name__ == "__main__":
    unittest.main()
