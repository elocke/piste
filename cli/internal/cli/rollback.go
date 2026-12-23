package cli

// Rolling back, when pkgs update's build still fails after its fixes: what the
// follow and agents steps and a re-derived hash changed goes back to what the
// inputs step left, and the build runs once more without it. The engine's own
// move and the plain input update stay.

import (
	"bytes"
	"fmt"
	"os"
	"slices"
)

// changedFiles are the files that no longer hold what was recorded.
func changedFiles(files []keptFile) []keptFile {
	var changed []keptFile
	for _, k := range files {
		b, err := os.ReadFile(k.path)
		if (err == nil) != k.existed || !bytes.Equal(b, k.held) {
			changed = append(changed, k)
		}
	}
	return changed
}

func pathsOf(files []keptFile) []string {
	var paths []string
	for _, k := range files {
		paths = append(paths, k.path)
	}
	return paths
}

// inputsDone marks what a rollback returns to: from here, keep also records
// what a file holds before the later steps change it.
func (r *updateRun) inputsDone() { r.since = nil }

// rollsBackTo is what a rollback leaves in a kept file; rollBackTo changes it,
// for a step whose file also holds what isn't a move.
func (r *updateRun) rollsBackTo(path string) []byte {
	i := slices.IndexFunc(r.since, func(k keptFile) bool { return k.path == path })
	return r.since[i].held
}

func (r *updateRun) rollBackTo(path string, held []byte) {
	i := slices.IndexFunc(r.since, func(k keptFile) bool { return k.path == path })
	r.since[i].held = held
}

// restoreSinceInputs puts those files back.
func (r *updateRun) restoreSinceInputs() error {
	for _, k := range changedFiles(r.since) {
		var err error
		if k.existed {
			// An existing file keeps its mode.
			err = os.WriteFile(k.path, k.held, 0o644)
		} else {
			err = os.Remove(k.path)
		}
		if err != nil {
			return fmt.Errorf("rolling back %s: %w", k.path, err)
		}
	}
	return nil
}

// rollback follows a build that failed with exit code rc when follow or agents
// had moved something: it puts the files back and builds without the moves. A
// re-derived hash goes back too, as it may be a moved version's; one that was
// stale without the moves is re-derived again by that build's fixes. A build
// that then works lets the run go on, as a failed step.
func (r *updateRun) rollback(rc int, build func() (int, error)) error {
	a := r.a
	what := slices.Concat(r.moves, r.rehashed)
	a.warn(fmt.Sprintf("Build failed (exit code %d): rolling back what this run moved after the input update, and building again.", rc))
	r.sayRolledBack(rc, what)
	if err := r.restoreSinceInputs(); err != nil {
		return err
	}
	r.rehashed, r.rewritten = nil, nil // undone with the files
	again, err := r.buildWith(pkgsBuildFixes(), build)
	if err != nil {
		return err
	}
	if again != 0 {
		a.errorf(fmt.Sprintf("Build failed again without them (exit code %d): nothing on this machine changed.", again))
		a.fixHint("")
		return ExitError{1}
	}
	a.success("✓ Built without them")
	// Said again at the end of the run, after all the switch prints, less the
	// hashes that are back in.
	what = slices.DeleteFunc(what, func(w string) bool { return slices.Contains(r.rehashed, w) })
	r.rolledBack = func() { r.sayRolledBack(rc, what) }
	return errStepFailed
}

// sayRolledBack names what was rolled back, and why.
func (r *updateRun) sayRolledBack(rc int, what []string) {
	r.a.warn(fmt.Sprintf("Rolled back, as the build failed (exit code %d) with these in:", rc))
	for _, w := range what {
		r.a.info("  " + w)
	}
}
