package userscope

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The antigravity (agy) hooks: one owned top-level entry, named by the manifest,
// in ~/.gemini/config/hooks.json (agy keys its hooks file by hook name).

const agyGroup = `{"matcher": "run_command", "hooks": [{"type": "command", "command": "\"$HOME/.local/share/piste-agents/hooks/bin/agy-adapter\" \"$HOME/.local/share/piste-agents/hooks/bin/piste-guard\"", "timeout": 45}]}`

func agyManifest(t *testing.T, groups ...string) *Manifest {
	raw := `{"version": 2, "hooks": {"antigravity": {"target": ".gemini/config/hooks.json", "name": "piste-harness", "hooks": {"PreToolUse": [` + strings.Join(groups, ", ") + `]}}}}`
	return &Manifest{Version: float64(2), Raw: parse(t, raw).(*Obj)}
}

func emptyManifest(t *testing.T) *Manifest {
	return &Manifest{Version: float64(2), Raw: parse(t, `{"version": 2, "hooks": {}}`).(*Obj)}
}

// syncAgy runs the hook steps with no harness CLIs (none is declared, so none
// is started) and returns the failure count.
func (e *env) syncAgy(m *Manifest) int {
	cb, xb := ClaudeBin, CodexBin
	ClaudeBin, CodexBin = filepath.Join(e.home, "no-claude"), filepath.Join(e.home, "no-codex")
	defer func() { ClaudeBin, CodexBin = cb, xb }()
	e.out.Reset()
	e.errw.Reset()
	n, err := SyncHooks(m, e.ledger, e.home, false, &e.out, &e.errw)
	if err != nil {
		e.t.Fatal(err)
	}
	return n
}

func (e *env) agyFile(t *testing.T) *Obj {
	return parse(t, e.read(".gemini/config/hooks.json")).(*Obj)
}

const agyForeign = `{"on-stop": {"Stop": [{"command": "./notify.sh"}]}}`

func TestAgySyncWritesTheOwnedEntryBesideForeignOnes(t *testing.T) {
	e := newEnv(t)
	e.write(".gemini/config/hooks.json", agyForeign)
	if n := e.syncAgy(agyManifest(t, agyGroup)); n != 0 {
		t.Fatalf("%d failures: %s", n, e.errw.String())
	}
	f := e.agyFile(t)
	if !f.Has("on-stop") || canonical(f.Get("on-stop")) != canonical(parse(t, agyForeign).(*Obj).Get("on-stop")) {
		t.Fatalf("foreign entry changed: %s", e.read(".gemini/config/hooks.json"))
	}
	own, _ := f.Get("piste-harness").(*Obj)
	if own == nil {
		t.Fatalf("no owned entry: %s", e.read(".gemini/config/hooks.json"))
	}
	if canonical(own.Get("PreToolUse")) != canonical(parse(t, `[`+agyGroup+`]`)) {
		t.Fatalf("owned groups: %s", canonical(own.Get("PreToolUse")))
	}
	if !strings.Contains(e.out.String(), "updating owned hook entry") {
		t.Fatalf("no report: %q", e.out.String())
	}
}

func TestAgySyncCreatesTheFileAndIsIdempotent(t *testing.T) {
	e := newEnv(t)
	e.syncAgy(agyManifest(t, agyGroup))
	first := e.read(".gemini/config/hooks.json")
	e.syncAgy(agyManifest(t, agyGroup))
	if e.read(".gemini/config/hooks.json") != first {
		t.Fatal("second sync changed the file")
	}
	if strings.Contains(e.out.String(), "updating") {
		t.Fatalf("second sync reported a change: %q", e.out.String())
	}
}

func TestAgySyncReplacesAStaleOwnedEntryAndRetractsIt(t *testing.T) {
	e := newEnv(t)
	e.write(".gemini/config/hooks.json", agyForeign)
	e.syncAgy(agyManifest(t, agyGroup))
	newer := strings.Replace(agyGroup, `"timeout": 45`, `"timeout": 60`, 1)
	e.syncAgy(agyManifest(t, newer))
	own := e.agyFile(t).Get("piste-harness").(*Obj)
	if !strings.Contains(canonical(own.Get("PreToolUse")), `"timeout":60`) {
		t.Fatalf("not replaced: %s", canonical(own))
	}
	// No antigravity hooks declared any more: the owned entry goes, the foreign one stays.
	e.syncAgy(emptyManifest(t))
	f := e.agyFile(t)
	if f.Has("piste-harness") || !f.Has("on-stop") {
		t.Fatalf("after retract: %s", e.read(".gemini/config/hooks.json"))
	}
	if e.ledgerObj().Has("antigravity_name") {
		t.Fatal("ledger still owns the entry")
	}
}

func TestAgySyncNeverTouchesAForeignEntryOfTheSameNameBeforeItOwnsOne(t *testing.T) {
	// Retracting with no ledger record removes nothing: only what piste wrote is piste's.
	e := newEnv(t)
	e.write(".gemini/config/hooks.json", `{"piste-harness": {"Stop": [{"command": "./mine.sh"}]}}`)
	e.syncAgy(emptyManifest(t))
	if !e.agyFile(t).Has("piste-harness") {
		t.Fatal("removed an entry piste never wrote")
	}
}

func TestAgySyncRefusesUnreadableJSONAndLeavesTheFile(t *testing.T) {
	e := newEnv(t)
	e.write(".gemini/config/hooks.json", `{"a": `)
	cb, xb := ClaudeBin, CodexBin
	ClaudeBin, CodexBin = filepath.Join(e.home, "no-claude"), filepath.Join(e.home, "no-codex")
	defer func() { ClaudeBin, CodexBin = cb, xb }()
	n, err := SyncHooks(agyManifest(t, agyGroup), e.ledger, e.home, false, &e.out, &e.errw)
	if err != nil {
		t.Fatal(err)
	}
	if n != 1 || !strings.Contains(e.errw.String(), "antigravity:") {
		t.Fatalf("failures %d: %s", n, e.errw.String())
	}
	if e.read(".gemini/config/hooks.json") != `{"a": ` {
		t.Fatal("file was rewritten")
	}
}

func TestAgyDryRunWritesNothing(t *testing.T) {
	e := newEnv(t)
	cb, xb := ClaudeBin, CodexBin
	ClaudeBin, CodexBin = filepath.Join(e.home, "no-claude"), filepath.Join(e.home, "no-codex")
	defer func() { ClaudeBin, CodexBin = cb, xb }()
	if _, err := SyncHooks(agyManifest(t, agyGroup), e.ledger, e.home, true, &e.out, &e.errw); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(e.home, ".gemini/config/hooks.json")); err == nil {
		t.Fatal("dry run wrote the file")
	}
	if !strings.Contains(e.out.String(), "would update owned hook entry") {
		t.Fatalf("no dry-run report: %q", e.out.String())
	}
}

func TestAgyCheckRows(t *testing.T) {
	e := newEnv(t)
	m := agyManifest(t, agyGroup)
	state := func() string {
		rows, err := CheckHooks(m, e.home)
		if err != nil {
			t.Fatal(err)
		}
		for _, r := range rows {
			if r.Target == "antigravity:piste-harness" {
				return r.State
			}
		}
		t.Fatalf("no antigravity row: %v", rows)
		return ""
	}
	if s := state(); s != "missing" {
		t.Fatalf("before sync: %s", s)
	}
	e.syncAgy(m)
	if s := state(); s != "ok" {
		t.Fatalf("after sync: %s", s)
	}
	e.write(".gemini/config/hooks.json", `{"piste-harness": {"enabled": false}}`)
	if s := state(); s != "stale" {
		t.Fatalf("edited: %s", s)
	}
}

func TestAgySyncMovesTheOwnedEntryWhenTheTargetMoves(t *testing.T) {
	e := newEnv(t)
	e.write(".gemini/config/hooks.json", agyForeign)
	e.syncAgy(agyManifest(t, agyGroup))
	// capabilities.toml moves antigravity.hooks: the entry follows, and the
	// old file keeps only what piste never owned.
	moved := agyManifest(t, agyGroup)
	moved.Raw.Get("hooks").(*Obj).Get("antigravity").(*Obj).Set("target", ".gemini/hooks.json")
	if n := e.syncAgy(moved); n != 0 {
		t.Fatalf("%d failures: %s", n, e.errw.String())
	}
	old := e.agyFile(t)
	if old.Has("piste-harness") || !old.Has("on-stop") {
		t.Fatalf("old file after the move: %s", e.read(".gemini/config/hooks.json"))
	}
	if !parse(t, e.read(".gemini/hooks.json")).(*Obj).Has("piste-harness") {
		t.Fatalf("new file has no owned entry: %s", e.read(".gemini/hooks.json"))
	}
	if got := getS(e.ledgerObj(), "antigravity_target"); got != ".gemini/hooks.json" {
		t.Fatalf("ledger target %q", got)
	}
}
