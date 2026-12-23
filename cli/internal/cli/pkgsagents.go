package cli

// The agent pins of an overlay (agents/agents.lock) in pkgs update and pkgs:
// piste agents update --all, planned by userscope.PlanUpdate. A skill whose
// repo can't be read is left as locked and the rest still move.

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"

	"github.com/pelletier/go-toml/v2"

	"github.com/elocke/piste/cli/internal/agents/edit"
	"github.com/elocke/piste/cli/internal/agents/userscope"
)

// agentPlan resolves the update of the agent pins of the overlay at dir,
// writing nothing; nil when it has no agents.lock. The catalog is the
// checkout's, which the build uses (the switched generation's may be older).
func (a *App) agentPlan(dir string, progress io.Writer) (*userscope.UpdatePlan, error) {
	zone := filepath.Join(dir, "agents")
	if _, err := os.Stat(filepath.Join(zone, "agents.lock")); errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	base := ""
	if root, err := checkoutRoot(); err == nil {
		catalog := filepath.Join(root, "agents", "agents.base.toml")
		if _, err := os.Stat(catalog); err == nil {
			base = catalog
		}
	}
	// The zone as the person would type it: the commands it prints are pasted.
	if wd, err := os.Getwd(); err == nil {
		if rel, err := filepath.Rel(wd, zone); err == nil && filepath.IsLocal(rel) {
			zone = rel
		}
	}
	o := &agentsOpts{}
	return userscope.PlanUpdate(userscope.UpdateOptions{
		ZoneDir: zone, Base: base, Manifest: o.manifestPath(), All: true, SkipUnreachable: true,
		Observer: userscope.RealObserver{Home: o.homeDir()}, Out: progress, Nix: "nix", Claude: "claude",
	})
}

// sayAgentPlan prints what a plan moves (moved is the heading of that list)
// and what it leaves, and why.
func (a *App) sayAgentPlan(plan *userscope.UpdatePlan, moved string) {
	r := plan.Report
	if len(plan.Changes)+len(r.NeedsOK)+len(r.Held)+len(r.Kept)+len(r.Unreached)+len(r.Skipped) == 0 {
		a.info("Agent pins: up to date")
		return
	}
	a.info("Agent pins:")
	if len(plan.Changes) > 0 {
		fmt.Fprintf(a.Stdout, "\n%s:\n", moved)
		for _, c := range plan.Changes {
			fmt.Fprintln(a.Stdout, "  "+c.String())
		}
	}
	printPins(a.Stdout, r)
}

// agentsReport is piste pkgs's section on the agent pins; silent without an
// agents.lock.
func (a *App) agentsReport(flakeDir string) {
	plan, err := a.agentPlan(flakeDir, io.Discard)
	if err != nil {
		a.warn("Agent pins: " + err.Error())
		return
	}
	if plan != nil {
		fmt.Fprintln(a.Stdout)
		a.sayAgentPlan(plan, "would move")
	}
}

// agents is pkgs update's agents step: the pins move before the build, which
// installs them. A dry run says what would move and writes nothing.
func (r *updateRun) agents() error {
	if err := r.overlay(); err != nil {
		return err
	}
	a := r.a
	dir := r.overlayDir()
	failed := func(err error) error {
		a.warn(fmt.Sprintf("Agent pins: not updated: %v. To try again: %s pkgs update --only agents", err, a.piste()))
		return errStepFailed
	}
	plan, err := a.agentPlan(dir, a.Stdout)
	if err != nil {
		return failed(err)
	}
	if plan == nil {
		return nil
	}
	moved := "would move"
	if !r.o.dryRun {
		tomlFile, lockFile := filepath.Join(dir, "agents", "agents.toml"), filepath.Join(dir, "agents", "agents.lock")
		r.keep(tomlFile, lockFile)
		was, err := userscope.LoadLock(lockFile)
		if err != nil {
			return failed(err)
		}
		if err := plan.Write(); err != nil {
			return failed(err)
		}
		moved = "moved"
		for _, c := range plan.Changes {
			if c.Op == "~" {
				r.moves = append(r.moves, "agent pin "+c.String())
			}
		}
		if err := r.keepFillIns(plan.Changes, tomlFile, lockFile, was); err != nil {
			return err
		}
	}
	a.sayAgentPlan(plan, moved)
	return stepOK(len(plan.Unreached) == 0)
}

// keepFillIns has a rollback undo only the moves (~) among changes, once they
// are written: an entry filled in for a newly declared item (+), with the tag
// it moved to in agents.toml, and one dropped with its item (-) stay, as the
// build needs the lock to match what is declared. was is the lock before.
func (r *updateRun) keepFillIns(changes []userscope.Change, tomlFile, lockFile string, was userscope.ByKind) error {
	if !slices.ContainsFunc(changes, func(c userscope.Change) bool { return c.Op != "~" }) {
		return nil
	}
	lock, err := userscope.LoadLock(lockFile)
	if err != nil {
		return err
	}
	text := string(r.rollsBackTo(tomlFile))
	var declared struct {
		Skill []struct{ Name, Ref string }
	}
	if err := toml.Unmarshal([]byte(text), &declared); err != nil {
		return fmt.Errorf("%s: %w", tomlFile, err)
	}
	for _, c := range changes {
		switch {
		case c.Op == "~":
			lock[c.Kind][c.Name] = was[c.Kind][c.Name]
		case c.Op == "+" && c.Kind == "skill": // the only kind whose ref moves unasked
			ref, _ := lock[c.Kind][c.Name]["ref"].(string)
			for _, s := range declared.Skill {
				if s.Name != c.Name || s.Ref == ref {
					continue
				}
				if text, err = edit.SetTOMLValue(text, []string{"skill"}, "name", s.Name, "ref", s.Ref, ref); err != nil {
					return fmt.Errorf("%s: skill %s: %w", tomlFile, s.Name, err)
				}
			}
		}
	}
	r.rollBackTo(tomlFile, []byte(text))
	r.rollBackTo(lockFile, []byte(userscope.DumpLock(lock, "")))
	return nil
}
