package userscope

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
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
		nw, r, _, err := Update(zoneOf(t, decls+c.hold), old, nil, true, false, withOwn, io.Discard, "nix", "claude")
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
