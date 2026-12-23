package cli

// Re-deriving a fixed-output hash, one of pkgs update's build fixes. A line
// of the overlay's .nix files holding a hash says which derivation it is for,
// in a comment:
//
//	npmDepsHash = "sha256-…"; # piste: hash-for example-npm-deps
//
// When the build fails because that derivation's hash no longer matches, the
// hash nix got is written into the line. A mismatch no line names is left.

import (
	"bytes"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
)

var (
	// nix's own error, at the start of its lines (nom puts a border before
	// those of the copy in its summary): a builder's log lines carry a prefix.
	// got is an SRI hash and nothing else, as it is written into Nix source.
	mismatchError = regexp.MustCompile(`(?m)^(?:┃)?[ \t]*error: hash mismatch in fixed-output derivation '/nix/store/[a-z0-9]+-([A-Za-z0-9+._?=-]+)\.drv':[ \t]*\r?\n` +
		`(?:┃)?[ \t]*specified:[ \t]*(\S+)[ \t]*\r?\n` +
		`(?:┃)?[ \t]*got:[ \t]*(sha256-[A-Za-z0-9+/]{43}=|sha512-[A-Za-z0-9+/]{86}==|sha1-[A-Za-z0-9+/]{27}=)[ \t\r]*$`)
	hashMarker = regexp.MustCompile(`#\s*piste:\s*hash-for\s+([A-Za-z0-9+._?=-]+)`)
	// A quoted hash as nix writes or reads one (SRI, algo:…, base32 or hex),
	// or an empty string waiting for one.
	quotedHash = regexp.MustCompile(`"((sha(1|256|512)[-:][A-Za-z0-9+/=]+)|[0-9a-df-np-sv-z]{52}|[0-9a-f]{64}|)"`)
	// The version in a derivation name, to match a marker across bumps.
	drvVersion = regexp.MustCompile(`-(v?\d+(\.\d+)+([-.](rc|alpha|beta|pre)(\.?\d+)?)?|\d+-unstable-\d{4}-\d{2}-\d{2})(-|$)`)
)

// hashMismatch is one fixed-output hash mismatch nix reported: the
// derivation's name (no store hash, no .drv) and the two hashes.
type hashMismatch struct{ drv, specified, got string }

// hashMismatches are the mismatches in a build's output, each once.
func hashMismatches(output string) []hashMismatch {
	var ms []hashMismatch
	for _, f := range mismatchError.FindAllStringSubmatch(ansiEscape.ReplaceAllString(output, ""), -1) {
		if m := (hashMismatch{drv: f[1], specified: f[2], got: f[3]}); !slices.Contains(ms, m) {
			ms = append(ms, m)
		}
	}
	return ms
}

// markerMatches says whether a marker naming marker is for the derivation
// drv: the exact name, or the name with its version taken out
// (example-1.2.3-npm-deps is example-npm-deps).
func markerMatches(marker, drv string) bool {
	return marker == drv || marker == drvVersion.ReplaceAllString(drv, "$6")
}

// rewriteHash is line with its one quoted hash replaced by got. false when
// the line is a comment, or holds no quoted hash or more than one.
func rewriteHash(line, got string) (string, bool) {
	at := hashMarker.FindStringIndex(line)
	if at == nil || strings.HasPrefix(strings.TrimSpace(line), "#") {
		return line, false
	}
	found := quotedHash.FindAllStringIndex(line[:at[0]], -1)
	if len(found) != 1 {
		return line, false
	}
	return line[:found[0][0]] + `"` + got + `"` + line[found[0][1]:], true
}

// markedLine is a line with a hash marker: its file, its number and the
// derivation it names.
type markedLine struct {
	path, name string
	line       int
	text       string
}

// markedLines are the hash markers in the .nix files under dir. Hidden
// directories are skipped, and symlinks aren't followed or written through.
func markedLines(dir string) []markedLine {
	var found []markedLine
	_ = filepath.WalkDir(dir, func(path string, e fs.DirEntry, err error) error {
		switch {
		case err != nil:
			return nil
		case e.IsDir() && path != dir && strings.HasPrefix(e.Name(), "."):
			return filepath.SkipDir
		case !e.Type().IsRegular() || filepath.Ext(path) != ".nix":
			return nil
		}
		b, err := os.ReadFile(path)
		if err != nil {
			return nil
		}
		for i, text := range strings.Split(string(b), "\n") {
			if m := hashMarker.FindStringSubmatch(text); m != nil && !strings.HasPrefix(strings.TrimSpace(text), "#") {
				found = append(found, markedLine{path: path, name: m[1], line: i, text: text})
			}
		}
		return nil
	})
	return found
}

// syncBuffer is a buffer two writers can fill at once: a build's stdout and
// stderr.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) Reset()         { s.b.Reset() }
func (s *syncBuffer) String() string { return s.b.String() }

// rederiveHashes is the build fix: for each mismatch of the last build that
// a line of the overlay is marked for, it writes the hash nix got into it.
// nix can stop at the first mismatch, so it is called after each build that
// fails; a line it wrote already is left, so it writes at most each line once.
func (r *updateRun) rederiveHashes() (bool, error) {
	a := r.a
	changed := false
	for _, m := range hashMismatches(r.built.String()) {
		var lines []markedLine
		for _, l := range markedLines(r.overlayDir()) {
			if markerMatches(l.name, m.drv) {
				lines = append(lines, l)
			}
		}
		// Several lines for one name (a hash for each host or system): the
		// one holding the hash the build expected.
		if len(lines) > 1 {
			lines = slices.DeleteFunc(lines, func(l markedLine) bool { return !strings.Contains(l.text, `"`+m.specified+`"`) })
			if len(lines) == 0 {
				a.warn(fmt.Sprintf("Several lines are marked for %s and none holds %s: none rewritten.", m.drv, m.specified))
			}
		}
		for _, l := range lines {
			rel, err := filepath.Rel(r.overlayDir(), l.path)
			if err != nil {
				return changed, err
			}
			where := fmt.Sprintf("overlays/%s/%s:%d", r.name, filepath.ToSlash(rel), l.line+1)
			text, ok := rewriteHash(l.text, m.got)
			if !ok {
				a.warn(fmt.Sprintf("%s is marked for %s but doesn't hold one quoted hash: not rewritten.", where, m.drv))
				continue
			}
			if text == l.text || slices.Contains(r.rewritten, where) {
				continue
			}
			b, err := os.ReadFile(l.path)
			if err != nil {
				return changed, err
			}
			all := strings.Split(string(b), "\n")
			all[l.line] = text
			r.keep(l.path)
			// An existing file keeps its mode.
			if err := os.WriteFile(l.path, []byte(strings.Join(all, "\n")), 0o644); err != nil {
				return changed, err
			}
			a.info(fmt.Sprintf("Re-derived the hash of %s in %s: %s → %s", m.drv, where, m.specified, m.got))
			r.rewritten = append(r.rewritten, where)
			r.rehashed = append(r.rehashed, fmt.Sprintf("hash of %s in %s: %s → %s", m.drv, where, m.specified, m.got))
			changed = true
		}
	}
	if changed {
		a.info("Building again...")
	}
	return changed, nil
}
