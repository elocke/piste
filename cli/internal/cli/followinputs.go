package cli

// Inputs that follow releases, a step of pkgs update. The url line of an
// overlay's input says so in a comment:
//
//	inputs.example.url = "github:example/example/v1.0.0"; # piste: follow-releases
//
// nix flake update never moves an input off the tag it names, so this step
// moves the tag to the source's newest stable one and locks that input. It is
// a step of its own after the plain input update, so an input that can't move
// doesn't undo the others.

import (
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/elocke/piste/cli/internal/release"
	"github.com/elocke/piste/cli/internal/ui"
)

// tagsWait is the longest one source's tags are waited for.
const tagsWait = 30 * time.Second

// followed is a marked input: the tag it is on and its source's newest (the
// same tag when nothing is newer).
type followed struct{ input, tag, newest string }

// followedInputs looks up each input flakeNix marks; git runs in dir. ok is
// false when one couldn't be, which it has named.
func (a *App) followedInputs(dir, flakeNix string) (found []followed, ok bool) {
	ok = true
	for _, f := range release.FollowedInputs(flakeNix) {
		why := ""
		switch {
		case f.Input == "":
			why = fmt.Sprintf("flake.nix:%d is marked but holds no input's url = \"…\"", f.Line)
		case f.Tag == "":
			why = fmt.Sprintf("%s: %s names no version tag to move from", f.Input, f.URL)
		default:
			tags, err := release.RemoteTags(dir, f.Source, tagsWait)
			if err == nil {
				newest, _ := release.NewestTag(f.Tag, tags)
				found = append(found, followed{f.Input, f.Tag, newest})
				continue
			}
			why = fmt.Sprintf("%s: couldn't list its tags: %v", f.Input, err)
		}
		a.warn("Release-following inputs: " + why)
		ok = false
	}
	return found, ok
}

// overlayDir is the directory of the overlay this run updates.
func (r *updateRun) overlayDir() string { return filepath.Join(r.mv.Root, "overlays", r.name) }

// follow moves each marked input to its newest release and locks it. One that
// nix can't lock goes back to the tag it was on.
func (r *updateRun) follow() error {
	a, dir := r.a, r.overlayDir()
	nixFile, lockFile := filepath.Join(dir, "flake.nix"), filepath.Join(dir, "flake.lock")
	text, err := os.ReadFile(nixFile)
	if err != nil {
		return err
	}
	inputs, ok := a.followedInputs(dir, string(text))
	for _, in := range inputs {
		if in.newest == in.tag {
			a.success(fmt.Sprintf("✓ overlays/%s: %s already %s", r.name, in.input, in.tag))
			continue
		}
		moved, can := release.MoveInput(string(text), in.input, in.newest)
		if !can {
			return fmt.Errorf("overlays/%s: couldn't rewrite %s's url", r.name, in.input)
		}
		lock, lockErr := os.ReadFile(lockFile)
		r.keep(nixFile, lockFile)
		if err := os.WriteFile(nixFile, []byte(moved), 0o644); err != nil {
			return err
		}
		if a.runChecked([]string{"nix", "flake", "update", in.input, "--flake", dir}, dir, a.gitSSHEnv(dir)) != nil {
			if err := os.WriteFile(nixFile, text, 0o644); err != nil {
				return err
			}
			if lockErr == nil {
				if err := os.WriteFile(lockFile, lock, 0o644); err != nil {
					return err
				}
			}
			a.errorf(fmt.Sprintf("overlays/%s: %s stays on %s: nix couldn't lock %s", r.name, in.input, in.tag, in.newest))
			ok = false
			continue
		}
		text = []byte(moved)
		r.moves = append(r.moves, fmt.Sprintf("input %s %s → %s", in.input, in.tag, in.newest))
		a.success(fmt.Sprintf("✓ overlays/%s: %s %s → %s", r.name, in.input, in.tag, in.newest))
	}
	return stepOK(ok)
}

// followWould says which marked inputs would move.
func (r *updateRun) followWould() error {
	text, err := os.ReadFile(filepath.Join(r.overlayDir(), "flake.nix"))
	if err != nil {
		return err
	}
	inputs, ok := r.a.followedInputs(r.overlayDir(), string(text))
	for _, in := range inputs {
		if in.newest != in.tag {
			r.a.info(fmt.Sprintf("would move %s %s → %s", in.input, in.tag, in.newest))
		}
	}
	return stepOK(ok)
}

// followReport is piste pkgs' lines for the marked inputs: those behind, and
// nothing when none is marked.
func (a *App) followReport(dir, flakeNix string) {
	inputs, ok := a.followedInputs(dir, flakeNix)
	var rows [][]string
	for _, in := range inputs {
		if in.newest != in.tag {
			rows = append(rows, []string{in.input, in.tag + " → " + in.newest})
		}
	}
	switch {
	case len(rows) > 0:
		fmt.Fprintln(a.Stdout, "Release-following inputs:")
		fmt.Fprint(a.Stdout, ui.For(a.Stdout).Table([]string{"Input", "Version"}, rows))
	case ok && len(inputs) > 0:
		fmt.Fprintln(a.Stdout, "Release-following inputs: up to date")
	}
}
