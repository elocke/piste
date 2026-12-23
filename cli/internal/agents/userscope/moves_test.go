package userscope

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func zoneOf(t *testing.T, text string) *Zone {
	t.Helper()
	f := filepath.Join(t.TempDir(), "agents.toml")
	if err := os.WriteFile(f, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	z, err := NewZone([]string{f}, nil)
	if err != nil {
		t.Fatal(err)
	}
	return z
}

// --all --from-installed records what this machine already runs, so its
// marketplaces and plugins need no OK; a hold still keeps its pins.
func TestUpdateAllFromInstalled(t *testing.T) {
	const decls = `
[[claude.marketplace]]
name   = "own"
source = "github:acme/own-market"

[[claude.plugin]]
id = "mine@own"
`
	old := emptyByKind()
	old["claude.marketplace"]["own"] = Item{"name": "own", "source": "github:acme/own-market", "commit": c40a}
	old["claude.plugin"]["mine@own"] = Item{"id": "mine@own", "version": "2.0.0"}
	for _, c := range []struct{ name, hold, commit, version string }{
		{"free", "", c40b, "3.0.0"},
		{"held", "hold = \"tested with 2.0.0\"\n", c40a, "2.0.0"},
	} {
		nw, r, _, err := Update(zoneOf(t, decls+c.hold), old, nil, true, false, false, withOwn, io.Discard, "nix", "claude")
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if got := gs(nw["claude.marketplace"]["own"], "commit"); got != c.commit {
			t.Errorf("%s: marketplace at %s, want %s", c.name, got, c.commit)
		}
		if got := gs(nw["claude.plugin"]["mine@own"], "version"); got != c.version {
			t.Errorf("%s: plugin %s, want %s", c.name, got, c.version)
		}
		if len(r.NeedsOK) != 0 || len(r.Held) != strings.Count(c.hold, "hold") {
			t.Errorf("%s: report %+v", c.name, r)
		}
	}
}

// Write changes every file or none: here the lock can't be written.
func TestUpdatePlanWriteIsWhole(t *testing.T) {
	dir := t.TempDir()
	toml, lock := filepath.Join(dir, "agents.toml"), filepath.Join(dir, "agents.lock")
	if err := os.WriteFile(toml, []byte("old"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(lock, 0o755); err != nil {
		t.Fatal(err)
	}
	p := &UpdatePlan{Files: map[string]string{toml: "new", lock: "new"}}
	names := func() string {
		es, _ := os.ReadDir(dir)
		var out []string
		for _, e := range es {
			out = append(out, e.Name())
		}
		return strings.Join(out, " ")
	}
	if err := p.Write(); err == nil {
		t.Fatal("no error with a directory at agents.lock")
	}
	if b, _ := os.ReadFile(toml); string(b) != "old" || names() != "agents.lock agents.toml" {
		t.Errorf("agents.toml is %q; the dir has %s", b, names())
	}
	os.Remove(lock)
	if err := p.Write(); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(toml)
	st, _ := os.Stat(toml)
	if string(b) != "new" || st.Mode().Perm() != 0o600 || names() != "agents.lock agents.toml" {
		t.Errorf("agents.toml is %q, mode %o; the dir has %s", b, st.Mode().Perm(), names())
	}
}

// A skill whose tag moved and whose commit can't be read then is left as it
// was: agents.toml and the lock name the old ref, and it is reported
// unreached. The move beside it, in the same agents.toml, stays.
func TestUpdateUnreachedAfterTagMove(t *testing.T) {
	const decls = `
[[skill]]
name   = "lost"
source = "github:acme/lost"
ref    = "v1.0.0"

[[skill]]
name   = "found"
source = "github:acme/found"
ref    = "v1.0.0"
`
	for _, c := range []struct{ name, decls, toml string }{
		{"beside another", decls, "ref    = \"v1.0.0\"\n\n[[skill]]\nname   = \"found\"\nsource = \"github:acme/found\"\nref    = \"v2.0.0\"\n"},
		{"alone", decls[:strings.Index(decls, "\n[[skill]]\nname   = \"found\"")], ""},
	} {
		old := emptyByKind()
		was := Item{"name": "lost", "source": "github:acme/lost", "path": ".", "ref": "v1.0.0", "commit": c40a, "narHash": "sha256-a"}
		old["skill"]["lost"] = was
		z := zoneOf(t, c.decls)
		mv := newMover(z, old, nil, false)
		mv.skipUnreachable = true
		for _, repo := range []string{"lost", "found"} {
			mv.tags["https://github.com/acme/"+repo+".git"] = map[string]string{"v1.0.0": c40a, "v2.0.0": c40b}
		}
		if err := mv.decide(withOwn); err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		// The repo stops answering between the tag listing and the lock.
		delete(mv.tags, "https://github.com/acme/lost.git")
		bin := t.TempDir()
		if err := os.WriteFile(filepath.Join(bin, "nix"), []byte("#!/bin/sh\necho 'got: sha256-b' >&2\nexit 1\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		t.Setenv("PATH", bin) // no git
		nw, err := mv.lock(withOwn, io.Discard, "nix", "claude")
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if got := nw["skill"]["lost"]; gs(got, "ref") != "v1.0.0" || gs(got, "commit") != c40a {
			t.Errorf("%s: lock entry %v, want the old one", c.name, got)
		}
		var toml string
		for _, text := range mv.manifests {
			toml = text
		}
		if c.toml == "" && len(mv.manifests) != 0 {
			t.Errorf("%s: agents.toml would be written:\n%s", c.name, toml)
		}
		if c.toml != "" && !strings.HasSuffix(toml, c.toml) {
			t.Errorf("%s: agents.toml:\n%s\nwant it to end:\n%s", c.name, toml, c.toml)
		}
		if u := mv.report.Unreached; len(u) != 1 || u[0].Name != "lost" || u[0].From != "v1.0.0" {
			t.Errorf("%s: unreached %+v", c.name, u)
		}
	}
}

// --all --from-installed records the Codex plugin versions installed here, an
// older one or a pre-release included, and asks for nothing. A hold keeps its
// entry, and so does a plugin that isn't installed here.
func TestUpdateAllFromInstalledCodex(t *testing.T) {
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "codex"), []byte(`#!/bin/sh
echo '{"installed": [
  {"pluginId": "up@m", "version": "1.1.0"},
  {"pluginId": "down@m", "version": "0.9.0-rc.1"},
  {"pluginId": "held@m", "version": "1.1.0"}]}'
`), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	old := emptyByKind()
	decls := ""
	for _, n := range []string{"up@m", "down@m", "held@m", "away@m"} {
		old["codex.plugin"][n] = Item{"id": n, "version": "1.0.0", "source": "local"}
		decls += "\n[[codex.plugin]]\nid = \"" + n + "\"\n"
		if n == "held@m" {
			decls += "hold = \"tested with 1.0.0\"\n"
		}
	}
	nw, r, _, err := Update(zoneOf(t, decls), old, nil, true, false, false, withOwn, io.Discard, "nix", "claude")
	if err != nil {
		t.Fatal(err)
	}
	for n, want := range map[string]string{"up@m": "1.1.0", "down@m": "0.9.0-rc.1", "held@m": "1.0.0", "away@m": "1.0.0"} {
		if got := gs(nw["codex.plugin"][n], "version"); got != want {
			t.Errorf("%s: version %s, want %s", n, got, want)
		}
	}
	if len(r.NeedsOK) != 0 || len(r.Held) != 1 {
		t.Errorf("report %+v", r)
	}
}

// A preview resolves a moving skill's commit without nix, says nothing of its
// narHash, and can't be written.
func TestPlanUpdatePreview(t *testing.T) {
	dir := t.TempDir()
	repo := filepath.Join(dir, "skills")
	git := func(args ...string) {
		t.Helper()
		if _, errs, code, err := run(append([]string{"git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", repo}, args...), time.Minute, nil, false); err != nil || code != 0 {
			t.Fatalf("git %v: %v %s", args, err, errs)
		}
	}
	if err := os.MkdirAll(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	git("init", "-q")
	git("commit", "-q", "--allow-empty", "-m", "one")
	t.Setenv("GIT_CONFIG_COUNT", "1")
	t.Setenv("GIT_CONFIG_KEY_0", "url.file://"+repo+".insteadOf")
	t.Setenv("GIT_CONFIG_VALUE_0", "https://github.com/acme/skills.git")
	zone := filepath.Join(dir, "agents")
	if err := os.MkdirAll(zone, 0o755); err != nil {
		t.Fatal(err)
	}
	const lock = "version = 1\n\n[[skill]]\nname = \"one\"\nsource = \"github:acme/skills\"\npath = \".\"\ncommit = \"" + c40a + "\"\nnarHash = \"sha256-a\"\n"
	for name, text := range map[string]string{
		"agents.toml": "[[skill]]\nname = \"one\"\nsource = \"github:acme/skills\"\n",
		"agents.lock": lock,
	} {
		if err := os.WriteFile(filepath.Join(zone, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	p, err := PlanUpdate(UpdateOptions{ZoneDir: zone, All: true, Preview: true, Observer: withOwn, Out: io.Discard,
		Nix: filepath.Join(dir, "no-nix"), Claude: filepath.Join(dir, "no-claude")})
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Changes) != 1 || len(p.Changes[0].Diff) != 1 || !strings.HasPrefix(p.Changes[0].Diff[0], "commit: "+c40a+" -> ") {
		t.Errorf("changes %v, want the commit alone", p.Changes)
	}
	if err := p.Write(); err == nil {
		t.Error("a preview was written")
	}
	if b, _ := os.ReadFile(filepath.Join(zone, "agents.lock")); string(b) != lock {
		t.Errorf("agents.lock is now\n%s", b)
	}
}
