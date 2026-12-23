package userscope

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// UpdateOptions is one `piste agents update`.
type UpdateOptions struct {
	ZoneDir  string // the zone's agents/ dir
	Base     string // the engine's agents.base.toml ("" = Manifest's copy)
	Manifest string // this host's installed manifest (may be absent)
	// Names are the items to move; All moves the text skills and lists the
	// rest. With neither, only what the lock lacks is filled in.
	Names         []string
	All           bool
	FromInstalled bool
	// SkipUnreachable reports a skill whose repo can't be read, or that nix
	// can't fetch, in Unreached and goes on with the rest.
	SkipUnreachable bool
	// Preview plans for showing only, without what is slow and only the lock
	// needs: no prefetch of a moving skill (its narHash) and no scratch install
	// of Claude plugins (their versions). Such a plan can't be written.
	Preview     bool
	Observer    Observer
	Out         io.Writer // progress
	Nix, Claude string
}

// UpdatePlan is a resolved update. Nothing is written until Write.
type UpdatePlan struct {
	Report
	Changes  []Change
	LockPath string
	Base     string
	Extends  bool // the root extends its zone: its own items only
	// Files is what Write writes, path to text: the agents.lock, and
	// agents.toml when a ref or version in it moved.
	Files map[string]string

	preview bool
}

// PlanUpdate resolves an update of the zone at o.ZoneDir.
func PlanUpdate(o UpdateOptions) (*UpdatePlan, error) {
	p := &UpdatePlan{LockPath: filepath.Join(o.ZoneDir, "agents.lock"), Base: o.Base, Files: map[string]string{}, preview: o.Preview}
	if p.Base == "" {
		p.Base = installedBase(o.Manifest)
	}
	var files []string
	if p.Base != "" {
		files = append(files, p.Base)
	}
	own := filepath.Join(o.ZoneDir, "agents.toml")
	z, err := NewZone(append(files, own), nil)
	if err != nil {
		return nil, err
	}
	// A root that extends its zone (an overlay's own agents/ beside its team
	// layer's) locks only what it declares: the shared catalog's items are in
	// the lock of the root with the policy.
	if p.Extends = z.Extends(own); p.Extends {
		z = z.Own(own)
	}
	old, err := LoadLock(p.LockPath)
	if err != nil {
		return nil, err
	}
	var names map[string]bool
	if !o.All {
		names = map[string]bool{}
		for _, n := range o.Names {
			names[n] = true
		}
	}
	nw, report, manifests, err := Update(z, old, names, o.FromInstalled, o.SkipUnreachable, o.Preview, o.Observer, o.Out, o.Nix, o.Claude)
	if err != nil {
		return nil, err
	}
	if p.Extends {
		// The catalog marketplaces its plugins name stay in this lock unless
		// the policy root's lock pins them; that lock comes from the
		// installed manifest when it is this zone's.
		var taken ByKind
		if _, statErr := os.Stat(o.Manifest); statErr == nil {
			m, err := LoadManifest(o.Manifest)
			if err == nil {
				taken, err = PolicyRootLock(m, o.ZoneDir)
			}
			if err != nil {
				return nil, err
			}
		}
		nw = OwnLock(z, nw, old, own, taken)
	}
	p.Report, p.Changes = *report, LockChanges(old, nw)
	command := "piste agents update"
	if o.ZoneDir != "agents" {
		command += " --zone " + shellWord(o.ZoneDir)
	}
	if o.Base != "" {
		command += " --base " + shellWord(o.Base)
	}
	for i := range p.NeedsOK {
		p.NeedsOK[i].Command = command + " " + shellWord(p.NeedsOK[i].Name)
	}
	for f, text := range manifests {
		p.Files[f] = text
	}
	p.Files[p.LockPath] = DumpLock(nw, "")
	return p, nil
}

// installedBase is the agents.base.toml an installed manifest names.
func installedBase(manifest string) string {
	b, err := os.ReadFile(manifest)
	if err != nil {
		return ""
	}
	v, err := ParseOrdered(b)
	if err != nil {
		return ""
	}
	o, _ := v.(*Obj)
	for _, e := range asAny(o.Get("thirdParty")) {
		if f, _ := e.(*Obj); str(f.Get("file")) == baseManifest {
			return str(f.Get("path"))
		}
	}
	return ""
}

// Write writes the plan's files: every new text first, beside its file, then
// the renames, so a full disk or a read-only file changes nothing. A rename
// that fails puts back the ones before it.
func (p *UpdatePlan) Write() (err error) {
	if p.preview {
		return errors.New("a preview of an update has no hashes to write")
	}
	type file struct {
		path, tmp string
		was       []byte // nil: there was no such file
	}
	var files []file
	defer func() {
		for _, f := range files {
			os.Remove(f.tmp)
		}
	}()
	for _, name := range sortedKeys(p.Files) {
		// Through a link: the file it names changes, not the link.
		path := name
		if real, err := filepath.EvalSymlinks(name); err == nil {
			path = real
		}
		mode := os.FileMode(0o644)
		was, err := os.ReadFile(path)
		if err == nil {
			if st, err := os.Stat(path); err == nil {
				mode = st.Mode().Perm()
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		f := file{path, path + ".piste-tmp", was}
		files = append(files, f)
		if err := os.WriteFile(f.tmp, []byte(p.Files[name]), mode); err != nil {
			return err
		}
	}
	for i, f := range files {
		if err := os.Rename(f.tmp, f.path); err != nil {
			for _, done := range files[:i] {
				if done.was == nil {
					os.Remove(done.path)
				} else {
					err = errors.Join(err, os.WriteFile(done.path, done.was, 0o644))
				}
			}
			return err
		}
	}
	return nil
}

// shellWord is s as one word of a command to paste.
func shellWord(s string) string {
	if s != "" && strings.Trim(s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-") == "" {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}
