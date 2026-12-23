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
	dir := filepath.Join(r.root, "overlays", r.name)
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
		r.keep(filepath.Join(dir, "agents", "agents.toml"), filepath.Join(dir, "agents", "agents.lock"))
		if err := plan.Write(); err != nil {
			return failed(err)
		}
		moved = "moved"
		for _, c := range plan.Changes {
			r.moves = append(r.moves, "agent pin "+c.String())
		}
	}
	a.sayAgentPlan(plan, moved)
	return stepOK(len(plan.Unreached) == 0)
}
