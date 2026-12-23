package cli

// piste pkgs update: this machine's packages up to date, within what its
// overlay owns. In order: the checkout to the newest engine release and this
// overlay's pin to it, the overlay's inputs (one marked to follow releases to
// its newest tag, followinputs.go), its agent pins (pkgsagents.go), a build
// with the version diff,
// the switch (runSwitch, every check piste switch makes), then the declared
// pnpm globals, on a Mac the declared Homebrew apps, and the after-switch
// steps the overlay declares (piste.updateSteps).
//
// The upgrades and the steps come after the switch, never before: the
// Homebrew taps are store paths only a switch moves, and pnpm may be in the
// new generation only. So a run that stops before the switch (a failed
// build, a no, --no-switch) changes nothing on the machine: only the
// overlay's files, left for the person to commit.

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"

	"github.com/spf13/cobra"

	"github.com/elocke/piste/cli/internal/agents/userscope"
	"github.com/elocke/piste/cli/internal/execx"
	"github.com/elocke/piste/cli/internal/outdated"
	"github.com/elocke/piste/cli/internal/platform"
	"github.com/elocke/piste/cli/internal/release"
	"github.com/elocke/piste/cli/internal/workspace"
)

// pkgsUpdateOpts are piste pkgs update's flags.
type pkgsUpdateOpts struct {
	yes, noSwitch, dryRun, greedy bool
	only                          []string
}

// updateSteps are the parts of the run --only picks: nix is the engine, the
// inputs, the build and the switch; agents the overlay's agent pins.
type updateSteps struct{ nix, agents, pnpm, brew, steps bool }

// stepsFor is what --only picks (every step, when none is named); brew is a
// Mac's only, and one whose config manages Homebrew (without --only, the
// brew step skips itself when it doesn't).
func stepsFor(only []string, darwin bool) (updateSteps, error) {
	if len(only) == 0 {
		return updateSteps{nix: true, agents: true, pnpm: true, brew: darwin, steps: true}, nil
	}
	var s updateSteps
	for _, o := range only {
		switch o {
		case "nix":
			s.nix = true
		case "agents":
			s.agents = true
		case "pnpm":
			s.pnpm = true
		case "brew":
			if !darwin {
				return updateSteps{}, errors.New("brew: Homebrew is managed on a Mac only")
			}
			if _, st := readBrewManifest(); st == brewOff {
				return updateSteps{}, errors.New("brew: Homebrew isn't managed by this machine's config")
			}
			s.brew = true
		case "steps":
			s.steps = true
		default:
			return updateSteps{}, fmt.Errorf("--only %q: it takes nix, agents, pnpm, brew or steps", o)
		}
	}
	return s, nil
}

func newPkgsUpdate(a *App) *cobra.Command {
	var o pkgsUpdateOpts
	c := &cobra.Command{
		Use:   "update",
		Short: "Bring this machine's packages up to date, then switch",
		Long: "Bring this machine's packages up to date, within what its overlay owns:\n\n" +
			"  1. the checkout to the newest piste release (a checkout on a branch pulls it),\n" +
			"     and this overlay's engine pin to that release;\n" +
			"  2. the overlay's inputs (nix flake update), nixpkgs-fresh included,\n" +
			"     and those marked to follow releases to their source's newest stable tag;\n" +
			"  3. the overlay's agent pins, if it has an agents/agents.lock: text skills\n" +
			"     move, newer pins of what runs code are listed with the command that moves\n" +
			"     them (piste agents update), and held pins stay;\n" +
			"  4. a build, with the version changes against the current generation (nh's\n" +
			"     dry switch; without nh, a plain build);\n" +
			"  5. the switch, once you say yes, with every check piste switch makes;\n" +
			"  6. then the pnpm globals of piste.packages.pnpm and, on a Mac, the declared\n" +
			"     Homebrew formulae and casks that brew lists as outdated;\n" +
			"  7. last, the after-switch steps of piste.updateSteps, if it declares any.\n\n" +
			"Nothing on this machine changes before the switch: after a failed build, a no or\n" +
			"--no-switch, only the checkout and the overlay's files (flake.nix, flake.lock,\n" +
			"agents/) have moved, the overlay's for you to commit once they work.\n\n" +
			"A build that still fails with a release-following input or an agent pin\n" +
			"moved has those rolled back, with any re-derived hash, and is run once more\n" +
			"with only the plain input update. What was rolled back is named, a build\n" +
			"that then works is switched as usual, and the run exits 1.\n\n" +
			"Other overlays keep their engine pins (piste update moves them). A marked\n" +
			"input that can't move, agent pins, a pnpm or Homebrew upgrade or a step that\n" +
			"fails is named, the run goes on, and it exits 1. --only agents moves the pins\n" +
			"alone; --only pnpm, brew or steps runs against what is switched now, with no\n" +
			"build. --dry-run runs the steps' checks.",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			return a.pkgsUpdate(o)
		},
	}
	f := c.Flags()
	f.BoolVarP(&o.yes, "yes", "y", false, "switch without asking")
	f.BoolVar(&o.noSwitch, "no-switch", false, "stop after the build: nothing on this machine changes")
	f.StringSliceVar(&o.only, "only", nil, "only these steps: nix (the engine, inputs, build and switch), agents, pnpm, brew or steps (repeatable)")
	f.BoolVar(&o.dryRun, "dry-run", false, "print the moves and the upgrades, and change nothing")
	f.BoolVar(&o.greedy, "greedy", false, "also upgrade the casks that update themselves (brew upgrade --greedy)")
	return c
}

// pkgsStep is one part of pkgs update; pkgsSteps lists them in order. A
// step's run or would returns nil, errStepFailed (it has named what failed:
// the run goes on and exits 1), errStopUpdate (no later step runs: not a
// failure) or an error that ends the run.
type pkgsStep struct {
	name string
	// picked says whether --only's choice includes the step.
	picked func(updateSteps) bool
	// run does the step; would is its --dry-run form, which changes nothing
	// (nil: a dry run has nothing to say).
	run, would func(*updateRun) error
}

var (
	errStepFailed = errors.New("a pkgs update step failed")
	errStopUpdate = errors.New("pkgs update stops here")
)

// pkgsSteps are pkgs update's steps. The upgrades follow the switch (see
// above), so a nix step that fails or stops keeps them from running.
func pkgsSteps() []pkgsStep {
	nix := func(s updateSteps) bool { return s.nix }
	agents := func(s updateSteps) bool { return s.agents }
	pnpm := func(s updateSteps) bool { return s.pnpm }
	brew := func(s updateSteps) bool { return s.brew }
	steps := func(s updateSteps) bool { return s.steps }
	return []pkgsStep{
		{name: "release", picked: nix, run: (*updateRun).release, would: (*updateRun).release},
		{name: "inputs", picked: nix, run: (*updateRun).inputs, would: (*updateRun).inputs},
		{name: "follow", picked: nix, run: (*updateRun).follow, would: (*updateRun).followWould},
		{name: "agents", picked: agents, run: (*updateRun).agents, would: (*updateRun).agents},
		{name: "build", picked: nix, run: (*updateRun).build},
		{name: "switch", picked: nix, run: (*updateRun).switchNow},
		{name: "pnpm", picked: pnpm, run: (*updateRun).pnpm, would: (*updateRun).pnpmWould},
		{name: "brew", picked: brew, run: (*updateRun).brew, would: (*updateRun).brewWould},
		{name: "steps", picked: steps, run: (*updateRun).steps, would: (*updateRun).stepsWould},
	}
}

// buildFix is what a failed build may be retried after: it reports whether it
// changed something worth building again. It is called again when that build
// fails too, so it must run out of things to change.
type buildFix func(*updateRun) (changed bool, err error)

// pkgsBuildFixes are the build step's fixes, tried in order.
func pkgsBuildFixes() []buildFix { return []buildFix{(*updateRun).rederiveHashes} }

// buildWith runs build and, while it fails, the fixes in order: each builds
// again after every change it makes, until it has none left. The exit code is
// the last build's.
func (r *updateRun) buildWith(fixes []buildFix, build func() (int, error)) (int, error) {
	rc, err := build()
	for _, fix := range fixes {
		for err == nil && rc != 0 {
			changed, ferr := fix(r)
			if ferr != nil {
				return rc, ferr
			}
			if !changed {
				break
			}
			rc, err = build()
		}
	}
	return rc, err
}

// updateRun is one run of pkgs update: its flags, and what a step leaves for
// the later ones.
type updateRun struct {
	a *App
	o pkgsUpdateOpts

	// The release step's: the platform, the checkout, the overlay's name in
	// it and the checkout's move.
	p          platform.Platform
	root, name string
	mv         checkoutMove

	// built is what the last build printed; kept only while a line of the
	// overlay is marked for a fix to read it (hashfix.go).
	built syncBuffer

	// kept is what each file a step may move held before the run, since what
	// each held before the steps after inputs changed it (rollback.go).
	kept, since []keptFile

	// moves names what follow and agents moved, rehashed the hashes the build
	// fix rewrote; rolledBack says what a failed build undid, when the run
	// went on (nil: nothing).
	moves, rehashed []string
	rolledBack      func()

	// needsOK are the agent pins that wait for an OK; okScrolled is set when a
	// later step printed below their list, so the run says it again at its end.
	needsOK    []userscope.Pin
	okScrolled bool

	// rewritten are the marked lines ("file:line") the build fix wrote: each
	// once, so the builds it asks for end.
	rewritten []string
}

// keptFile is one file as the run first found it.
type keptFile struct {
	path    string
	held    []byte
	existed bool
}

// keep records what each path holds: a step calls it before it changes a
// file. The first record of a path stands.
func (r *updateRun) keep(paths ...string) {
	for _, path := range paths {
		b, err := os.ReadFile(path)
		k := keptFile{path: path, held: b, existed: err == nil}
		for _, list := range []*[]keptFile{&r.kept, &r.since} {
			if !slices.ContainsFunc(*list, func(o keptFile) bool { return o.path == path }) {
				*list = append(*list, k)
			}
		}
	}
}

// moved are the kept files that have changed since the run began.
func (r *updateRun) moved() []string { return pathsOf(changedFiles(r.kept)) }

// commitFiles names the overlay's files to commit: its flake.nix and
// flake.lock when the inputs step ran, and whichever other file moved.
func (r *updateRun) commitFiles(moved []string) string {
	var names []string
	if slices.ContainsFunc(r.kept, func(k keptFile) bool { return filepath.Base(k.path) == "flake.nix" }) {
		names = []string{"flake.nix", "flake.lock"}
	}
	for _, path := range moved {
		rel, err := filepath.Rel(r.overlayDir(), path)
		if err == nil && !slices.Contains(names, rel) {
			names = append(names, rel)
		}
	}
	last := len(names) - 1
	if last < 1 {
		return strings.Join(names, "")
	}
	return strings.Join(names[:last], ", ") + " and " + names[last]
}

// runSteps runs the steps picked, in order.
func (r *updateRun) runSteps(steps []pkgsStep, picked updateSteps) error {
	failed := false
	for _, s := range steps {
		do := s.run
		if r.o.dryRun {
			do = s.would
		}
		if do == nil || !s.picked(picked) {
			continue
		}
		r.okScrolled = len(r.needsOK) > 0 && !r.o.dryRun
		err := do(r)
		if errors.Is(err, errStopUpdate) {
			break
		}
		if errors.Is(err, errStepFailed) {
			failed = true
		} else if err != nil {
			return err
		}
	}
	if r.o.dryRun {
		r.a.info("Dry run: nothing changed.")
	}
	if failed {
		return ExitError{1}
	}
	return nil
}

// pkgsUpdate is piste pkgs update. The commit hint, when the overlay's
// files moved, is its last line, whatever ends the run.
func (a *App) pkgsUpdate(o pkgsUpdateOpts) error {
	if o.yes && o.noSwitch {
		a.errorf("--yes switches without asking and --no-switch never switches: give one of them")
		return ExitError{1}
	}
	picked, err := stepsFor(o.only, runtime.GOOS == "darwin")
	if err != nil {
		a.errorf(err.Error())
		return ExitError{1}
	}
	// Without the nix step there is no build to stop after: the upgrades
	// would run, against --no-switch's promise. (The agent pins are only the
	// overlay's files.)
	if o.noSwitch && !picked.nix && (picked.pnpm || picked.brew || picked.steps) {
		does := "pnpm or brew upgrades it"
		if picked.steps {
			does = "steps runs its after-switch steps"
		}
		a.errorf("--no-switch changes nothing on this machine and --only " + does + ": give one of them")
		return ExitError{1}
	}
	r := &updateRun{a: a, o: o}
	defer func() {
		if r.rolledBack != nil {
			r.rolledBack()
		}
		if r.okScrolled {
			printNeedsOK(a.Stdout, r.needsOK)
		}
		if moved := r.moved(); len(moved) > 0 {
			a.info(fmt.Sprintf("Commit overlays/%s's %s once it works.", r.name, r.commitFiles(moved)))
		}
	}()
	return r.runSteps(pkgsSteps(), picked)
}

// overlay finds this machine's overlay in the checkout, once.
func (r *updateRun) overlay() error {
	if r.name != "" {
		return nil
	}
	a := r.a
	p, err := a.plat()
	if err != nil {
		return err
	}
	root, err := checkoutRoot()
	if err != nil {
		a.errorf(err.Error())
		return ExitError{1}
	}
	name, in := workspace.OverlayOf(root, p.FlakeDir)
	if !in {
		a.errorf(fmt.Sprintf("piste pkgs update moves an overlay of the piste checkout, and %s isn't one: run it in %s/overlays/<name>, or give --overlay <name>", p.FlakeDir, root))
		return ExitError{1}
	}
	r.p, r.root, r.name = p, root, name
	return nil
}

// overlayDir is the directory of the overlay this run updates. Every path a
// step keeps is under it, so one file has one name: r.root is resolved, and
// r.p.FlakeDir may go through a symlink (PISTE_FLAKE).
func (r *updateRun) overlayDir() string { return filepath.Join(r.root, "overlays", r.name) }

// release moves the checkout to the newest release. A git refusal stops
// before any overlay is touched.
func (r *updateRun) release() error {
	if err := r.overlay(); err != nil {
		return err
	}
	mv, err := r.a.moveCheckout(r.o.dryRun, []string{r.name})
	if err != nil {
		return err
	}
	r.mv = mv
	return nil
}

// inputs moves this overlay's engine pin and updates its inputs.
func (r *updateRun) inputs() error {
	a := r.a
	label := "overlays/" + r.name
	dir := r.overlayDir()
	r.keep(filepath.Join(dir, "flake.nix"), filepath.Join(dir, "flake.lock"))
	if _, ok := a.updateOverlayPin(r.mv.Root, r.name, r.mv.Newest, r.o.dryRun); !ok {
		a.errorf(fmt.Sprintf("Fix %s above, then run piste pkgs update again.", label))
		return ExitError{1}
	}
	a.otherPins(r.mv.Root, r.name, r.mv.Newest)
	r.inputsDone()
	return nil
}

// build builds the overlay, with the version diff when nh is here.
func (r *updateRun) build() error {
	a, p := r.a, r.p
	eo, err := a.engineOverride(p)
	if err != nil {
		return err
	}
	var argv []string
	if _, nerr := exec.LookPath("nh"); nerr == nil {
		t, err := a.gendiffTarget(p, "")
		if err != nil {
			return err
		}
		argv = a.gendiffCmd(p, t, eo)
		a.announceFlake(p, &eo)
		a.info("Building, with the version changes against the current generation...")
	} else {
		t, err := a.targetFor(p, "")
		if err != nil {
			return err
		}
		if argv, err = a.buildCmd(p, t, false, eo); err != nil {
			return err
		}
		a.announceFlake(p, &eo)
		a.info("Building (nh isn't installed, so no version changes are shown)...")
	}
	// Capturing pipes the build's output, which changes how nix draws its
	// progress: only an overlay with a marked hash pays that.
	build := func() (int, error) { return a.pass(argv, "") }
	if len(markedLines(r.overlayDir())) > 0 {
		build = func() (int, error) {
			r.built.Reset()
			return a.passTo(argv, "", &r.built)
		}
	}
	rc, err := r.buildWith(pkgsBuildFixes(), build)
	if err != nil {
		return err
	}
	if rc != 0 && len(r.moves) > 0 {
		return r.rollback(rc, build)
	}
	if rc != 0 {
		a.errorf(fmt.Sprintf("Build failed (exit code %d): nothing on this machine changed.", rc))
		a.fixHint("")
		return ExitError{1}
	}
	return nil
}

// switchNow switches, once asked. A release's Upgrading notes, printed with
// the checkout's move, are named again just before it (--yes doesn't wait).
func (r *updateRun) switchNow() error {
	a := r.a
	notSwitched := "nothing on this machine changed. To apply: " + a.piste() + " switch"
	if r.mv.Upgrading && !r.o.noSwitch {
		a.warn("Read the Upgrading notes above: your overlay may need a change for this release.")
	}
	switch {
	case r.o.noSwitch:
		a.info("Not switched (--no-switch): " + notSwitched)
		return errStopUpdate
	case !r.o.yes:
		yes, err := a.askSwitchNow()
		if err != nil {
			return err
		}
		if !yes {
			a.info("Not switched: " + notSwitched)
			return errStopUpdate
		}
	}
	return a.runSwitch("", false, false)
}

func (r *updateRun) pnpm() error      { return stepOK(r.a.pnpmUpgrade()) }
func (r *updateRun) pnpmWould() error { return stepOK(r.a.pnpmWould()) }
func (r *updateRun) brew() error      { return stepOK(r.a.brewUpgrade(r.o.greedy)) }
func (r *updateRun) brewWould() error { return stepOK(r.a.brewWould(r.o.greedy)) }

func (r *updateRun) steps() error      { return stepOK(r.a.stepsRun()) }
func (r *updateRun) stepsWould() error { return stepOK(r.a.stepsCheck()) }

// stepOK is a step's result from an upgrade that has named its own failure.
func stepOK(ok bool) error {
	if !ok {
		return errStepFailed
	}
	return nil
}

// askSwitchNow asks "Switch now?" before pkgs update's switch. Ctrl+C at
// the question stops the run ("Aborted!", exit 1); input that ends there
// (no terminal, no --yes) is a no.
func (a *App) askSwitchNow() (bool, error) {
	yes, err := a.confirm("Switch now?")
	switch {
	case errors.Is(err, errAborted) && a.useForms():
		return false, a.aborted(err)
	case errors.Is(err, errAborted):
		// The input ended at the prompt: its line ends here.
		fmt.Fprintln(a.Stdout)
		return false, nil
	}
	return yes, err
}

// otherPins names each other overlay of the checkout whose engine pin is a
// release behind newest: piste update moves those, this command doesn't.
func (a *App) otherPins(root, name, newest string) {
	if newest == "" {
		return
	}
	overlays, _ := workspace.Overlays(root)
	for _, o := range overlays {
		if o == name {
			continue
		}
		if tag := pinOf(root, o); tag != "" && release.Newer(newest, tag) {
			a.info(fmt.Sprintf("overlays/%s's engine is on %s: piste update moves it", o, tag))
		}
	}
}

// pinOf is the release overlays/<name>'s engine pin names; "" when it
// names none.
func pinOf(root, name string) string {
	b, err := os.ReadFile(filepath.Join(root, "overlays", name, "flake.nix"))
	if err != nil {
		return ""
	}
	url, _ := release.ReadPin(string(b))
	return release.PinTag(url)
}

// pnpmNone is the line for a profile with no piste-pnpm.
const pnpmNone = "pnpm globals: none declared (piste.packages.pnpm in home.nix)"

// pnpmUpgrade upgrades the declared pnpm globals of the switched profile
// (piste-pnpm upgrade, the terminal inherited); false when it failed.
func (a *App) pnpmUpgrade() bool {
	tool := a.pnpmTool()
	if tool == "" {
		a.info(pnpmNone)
		return true
	}
	a.info("Upgrading the pnpm globals...")
	if res, err := a.runner().Run(context.Background(), execx.Cmd{Argv: []string{tool, "upgrade"}, Passthrough: true}); err != nil {
		a.warn(fmt.Sprintf("pnpm globals: some didn't upgrade (piste-pnpm upgrade %s). To try again: %s pkgs update --only pnpm", failure(res, err), a.piste()))
		return false
	}
	a.success("✓ pnpm globals upgraded")
	return true
}

// pnpmWould says which declared pnpm globals an upgrade would move.
func (a *App) pnpmWould() bool {
	items, declared, err := a.pnpmOutdated()
	switch {
	case err != nil:
		a.warn("pnpm globals: " + err.Error())
		return false
	case !declared:
		a.info(pnpmNone)
	case len(items) == 0:
		a.info("pnpm globals: up to date")
	}
	for _, it := range items {
		a.info(fmt.Sprintf("pnpm globals: would upgrade %s %s → %s", it.Name, it.Current, it.Latest))
	}
	return true
}

// brewOutdatedSaid is brewOutdated with the cases that end the step said:
// no manifest, an error (ok false) and nothing outdated. Homebrew off
// (homebrew.enable = false) isn't this config's: the step ends quietly.
// items is what to upgrade.
func (a *App) brewOutdatedSaid(greedy bool) (items []outdated.BrewItem, ok bool) {
	items, state, err := a.brewOutdated(greedy)
	switch {
	case state == brewNoList:
		a.info("Homebrew: no list of declared apps yet (" + brewManifest + "): a switch writes it")
	case state == brewOff:
	case err != nil:
		a.warn(fmt.Sprintf("Homebrew: %v. To try again: %s pkgs update --only brew", err, a.piste()))
		return nil, false
	case len(items) == 0:
		a.info("Homebrew: up to date")
	}
	return items, true
}

// brewUpgrade upgrades the declared Homebrew formulae and casks that brew
// lists as outdated: one brew upgrade for each kind that has any, the
// terminal inherited. false when a step failed; the other still runs.
func (a *App) brewUpgrade(greedy bool) bool {
	items, ok := a.brewOutdatedSaid(greedy)
	if !ok {
		return false
	}
	var formulae, casks []string
	for _, it := range items {
		if it.Cask {
			casks = append(casks, it.Name)
		} else {
			formulae = append(formulae, it.Name)
		}
	}
	caskArgs := []string{"--cask"}
	if greedy {
		caskArgs = append(caskArgs, "--greedy")
	}
	for _, k := range []struct {
		what  string
		args  []string
		names []string
	}{{"formulae", []string{"--formula"}, formulae}, {"casks", caskArgs, casks}} {
		if len(k.names) == 0 {
			continue
		}
		argv := append(append([]string{"brew", "upgrade"}, k.args...), k.names...)
		a.info(fmt.Sprintf("Upgrading the Homebrew %s: %s...", k.what, strings.Join(k.names, ", ")))
		if res, err := a.runner().Run(context.Background(), execx.Cmd{Argv: argv, Passthrough: true}); err != nil {
			a.warn(fmt.Sprintf("Homebrew: some %s didn't upgrade (%s %s). To try again: %s pkgs update --only brew", k.what, strings.Join(argv[:3], " "), failure(res, err), a.piste()))
			ok = false
			continue
		}
		a.success("✓ Homebrew " + k.what + " upgraded")
	}
	return ok
}

// failure says how a run that returned err ended: its exit code, else
// why it didn't run.
func failure(res execx.Result, err error) string {
	if res.ExitCode != 0 {
		return fmt.Sprintf("exited %d", res.ExitCode)
	}
	return "failed: " + err.Error()
}

// brewWould says which declared Homebrew apps an upgrade would move.
func (a *App) brewWould(greedy bool) bool {
	items, ok := a.brewOutdatedSaid(greedy)
	for _, it := range items {
		kind := ""
		if it.Cask {
			kind = " (cask)"
		}
		a.info(fmt.Sprintf("Homebrew: would upgrade %s%s %s → %s", it.Name, kind, it.Current, it.Latest))
	}
	return ok
}

// stepsRun runs the switched profile's after-switch steps (piste-update-steps
// run, the terminal inherited), and says nothing when none is declared; false
// when one failed, which the script has named.
func (a *App) stepsRun() bool {
	tool := a.stepsTool()
	if tool == "" {
		return true
	}
	a.info("Running the after-switch steps...")
	if res, err := a.runner().Run(context.Background(), execx.Cmd{Argv: []string{tool, "run"}, Passthrough: true}); err != nil {
		a.warn(fmt.Sprintf("After-switch steps: some failed (piste-update-steps run %s). To try again: %s pkgs update --only steps", failure(res, err), a.piste()))
		return false
	}
	a.success("✓ After-switch steps done")
	return true
}
