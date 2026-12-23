package cli

// The agent pins of an overlay (agents/agents.lock) in pkgs update and pkgs:
// piste agents update --all, planned by userscope.PlanUpdate. A skill whose
// repo can't be read, or that nix can't fetch, is left as locked and the rest
// still move.

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/pelletier/go-toml/v2"

	"github.com/elocke/piste/cli/internal/agents/edit"
	"github.com/elocke/piste/cli/internal/agents/userscope"
)

// agentPlan resolves the update of the agent pins of the overlay at dir,
// writing nothing; nil when it has no agents.lock. The catalog is the
// checkout's, which the build uses (the switched generation's may be older). A
// preview is for showing only (userscope.UpdateOptions.Preview).
func (a *App) agentPlan(dir string, preview bool, progress io.Writer) (*userscope.UpdatePlan, error) {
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
		ZoneDir: zone, Base: base, Manifest: o.manifestPath(), All: true, SkipUnreachable: true, Preview: preview,
		Observer: userscope.RealObserver{Home: o.homeDir()}, Out: progress, Nix: "nix", Claude: "claude",
	})
}

// sayAgentPlan prints what a plan moves (moved is the heading of that list)
// and what it leaves, and why.
func (a *App) sayAgentPlan(plan *userscope.UpdatePlan, moved string) {
	r := plan.Report
	if len(plan.Changes)+len(r.NeedsOK)+len(r.Held)+len(r.Kept)+len(r.Unreached)+len(r.Unlocked)+len(r.Incomplete)+len(r.Skipped) == 0 {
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
	plan, err := a.agentPlan(flakeDir, true, io.Discard)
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
	plan, err := a.agentPlan(dir, r.o.dryRun, a.Stdout)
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
		if err := r.keepUnmoved(plan.Changes, tomlFile, lockFile, was); err != nil {
			return err
		}
	}
	a.sayAgentPlan(plan, moved)
	r.needsOK = plan.NeedsOK
	return stepOK(len(plan.Unreached)+len(plan.Unlocked) == 0)
}

// declaredRefs is each skill's ref in an agents.toml.
func declaredRefs(text []byte) (map[string]string, error) {
	var declared struct {
		Skill []struct{ Name, Ref string }
	}
	if err := toml.Unmarshal(text, &declared); err != nil {
		return nil, err
	}
	refs := map[string]string{}
	for _, s := range declared.Skill {
		refs[s.Name] = s.Ref
	}
	return refs, nil
}

// movedPin says whether the update itself moved a pin, from its lock entries
// and the refs in agents.toml before the step: a skill (the one kind that moves
// unasked) that was locked as it is declared. Any other change follows the
// declarations: an item added or removed, or one changed by hand since. Nor is
// an incomplete entry filled in a move: a build would refuse the old one.
func movedPin(c userscope.Change, was, now userscope.Item, declared map[string]string) bool {
	if c.Op != "~" || c.Kind != "skill" || was["source"] != now["source"] || was["path"] != now["path"] || userscope.SkillLacks(was) != "" {
		return false
	}
	ref, _ := was["ref"].(string)
	if own, ok := declared[c.Name]; ok {
		return ref == own
	}
	return was["ref"] == now["ref"] // the catalog's: an update never moves its ref
}

// keepUnmoved records the pins the update moved, once they are written, and
// has a rollback undo only those: every other change to the lock, and the tag
// such a skill got in agents.toml, stays, as the build needs the lock to match
// what is declared. was is the lock before.
func (r *updateRun) keepUnmoved(changes []userscope.Change, tomlFile, lockFile string, was userscope.ByKind) error {
	lock, err := userscope.LoadLock(lockFile)
	if err != nil {
		return err
	}
	text := string(r.rollsBackTo(tomlFile))
	before, err := declaredRefs([]byte(text))
	if err != nil {
		return fmt.Errorf("%s: %w", tomlFile, err)
	}
	written, err := os.ReadFile(tomlFile)
	if err != nil {
		return err
	}
	after, err := declaredRefs(written)
	if err != nil {
		return fmt.Errorf("%s: %w", tomlFile, err)
	}
	moved := map[string]bool{} // skills
	for _, c := range changes {
		old := was[c.Kind][c.Name]
		if movedPin(c, old, lock[c.Kind][c.Name], before) {
			moved[c.Name] = true
			lock[c.Kind][c.Name] = old
			r.moves = append(r.moves, "agent pin "+c.String())
		}
	}
	for name, ref := range after {
		if moved[name] || ref == before[name] {
			continue
		}
		if text, err = edit.SetTOMLValue(text, []string{"skill"}, "name", name, "ref", before[name], ref); err != nil {
			return fmt.Errorf("%s: skill %s: %w", tomlFile, name, err)
		}
	}
	r.rollBackTo(tomlFile, []byte(text))
	if len(moved) < len(changes) {
		r.rollBackTo(lockFile, []byte(userscope.DumpLock(lock, "")))
	}
	return nil
}
