"""Tests for agents/hooks/role-guard.sh, the role-level guard every rendered
role carries (agents/agents/*.md): `writer` for a role that writes (the
implementer's block list: push, PR actions, deploys, switches), `read-only` for
one that doesn't (the common write forms). Accident guards (denylists), not
boundaries. Claude runs the script as the agent's PreToolUse Bash hook; agy runs
it through agy-adapter.py (the role's own hooks.json).
Run: python3 -m unittest discover -s tests/agents -p 'test_subagent_guards.py'"""

import json
import os
import pathlib
import re
import shutil
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
# PISTE_HOOKS_DIR / PISTE_ROLES_DIR point at agents/hooks and agents/agents when
# the tests run away from the repo (the Nix sandbox check).
AGENTS = pathlib.Path(os.environ.get("PISTE_ROLES_DIR", ROOT / "agents" / "agents"))
GUARD = pathlib.Path(os.environ.get("PISTE_HOOKS_DIR", ROOT / "agents" / "hooks")) / "role-guard.sh"
# The guard kind each engine role gets (writes: true -> writer).
KIND = {"adversarial-reviewer": "read-only", "implementer": "writer"}


def run_guard(name, cmd):
    event = json.dumps({"tool_name": "Bash", "tool_input": {"command": cmd}})
    return subprocess.run(["bash", str(GUARD), KIND[name], name], input=event, capture_output=True, text=True)


def blocked(name, cmd):
    """A deny is Claude's JSON answer on stdout, exit 0 (agy-adapter reads the same)."""
    r = run_guard(name, cmd)
    assert r.returncode == 0, f"{name}: exit {r.returncode}: {r.stderr}"
    if not r.stdout.strip():
        return False
    out = json.loads(r.stdout)["hookSpecificOutput"]
    assert out["hookEventName"] == "PreToolUse" and out["permissionDecision"] == "deny", out
    assert name in out["permissionDecisionReason"], out
    return True


CASES = {
    "adversarial-reviewer": (
        [
            "git diff $(git merge-base origin/main HEAD)...HEAD",
            "git log --oneline -20",
            "uv run pytest tests/ -x 2>&1 | tail -50",
            "grep -rn 'password' src/ 2>/dev/null",
            "terraform validate",
            "kustomize build env/prod | grep -c kind",
            "npm test >/dev/null 2>&1; echo $?",
            "gh pr view 12 --json files",
            "nix run .#piste -- build --host h",
        ],
        [
            "echo x > file.txt",
            "cat a >> b",
            "printf x | tee out",
            "sed -i 's/a/b/' f",
            "rm -rf build",
            "mv a b",
            "git commit -m x",
            "git push",
            "git checkout -- src/",
            "git stash",
            "gh pr comment 1 -b hi",
            "gh api -X POST repos/o/r/issues",
            "terraform apply",
            "kubectl delete pod x",
            "perl -pi -e 's/a/b/' f",
            "git -C ../repo commit -am x",
            "uv run pytest > out.txt 2>&1",
            "git merge feat/x",
            "piste switch",
            "nix run .#piste -- switch",
        ],
    ),
    "implementer": (
        [
            "git status",
            "git add -A && git commit -m 'feat(x): y'",
            "git checkout -b feat/x",
            "uv run pytest tests/",
            "npm test",
            "terraform validate",
            "kubectl get pods",
            "nix run .#piste -- build --host h",
        ],
        [
            "git push",
            "git push origin feat/x",
            "git commit --no-verify -m x",
            "git reset --hard origin/main",
            "git checkout main",
            "gh pr create --fill",
            "gh pr merge 1",
            "terraform apply",
            "kubectl apply -f x.yaml",
            "helm upgrade x y",
            "piste switch",
            "nix run .#piste -- switch",
            "darwin-rebuild switch --flake .",
        ],
    ),
}


class Frontmatter(unittest.TestCase):
    def test_shared_agents_are_named_after_their_file(self):
        for path in AGENTS.glob("*.md"):
            front = path.read_text().split("---", 2)[1]
            with self.subTest(agent=path.stem):
                self.assertRegex(front, rf"(?m)^name: {re.escape(path.stem)}$")
                self.assertRegex(front, r"(?m)^description: \S")
                self.assertRegex(front, r"(?m)^writes: (true|false)$")
                self.assertRegex(front, r"(?m)^tier: (max|heavy|medium|light)$")


@unittest.skipUnless(shutil.which("jq"), "jq not installed")
class Guards(unittest.TestCase):
    def test_guards(self):
        for name, (allow, deny) in CASES.items():
            for cmd in allow:
                with self.subTest(agent=name, allow=cmd):
                    self.assertFalse(blocked(name, cmd))
            for cmd in deny:
                with self.subTest(agent=name, deny=cmd):
                    self.assertTrue(blocked(name, cmd))

    def test_not_a_bash_event_is_no_opinion(self):
        for raw in ("", "not json", json.dumps({"tool_name": "Read", "tool_input": {"file_path": "x"}})):
            r = subprocess.run(["bash", str(GUARD), "writer", "x"], input=raw, capture_output=True, text=True)
            with self.subTest(raw=raw):
                self.assertEqual((r.returncode, r.stdout.strip()), (0, ""))

    def test_unknown_kind_is_refused_loudly(self):
        r = subprocess.run(["bash", str(GUARD), "nope", "x"], input="{}", capture_output=True, text=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("nope", r.stderr)


if __name__ == "__main__":
    unittest.main()
