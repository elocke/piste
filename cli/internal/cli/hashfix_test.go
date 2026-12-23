package cli

import (
	"slices"
	"testing"
)

// What nix prints, and what it looks like once nom (which nh pipes through)
// has coloured it and repeated it in its summary.
const (
	gotHash = "sha256-mOpuTyFvL7S2n/+bOkSELDhobKaF8/VdxIxdP7EQe+Q=" // gitleaks:allow
	oldHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

	plainMismatch = "building '/nix/store/pw0r1v1sdrjkixfqw6srwpnsq39jrrdb-example-1.2.3-npm-deps.drv'...\n" +
		"error: hash mismatch in fixed-output derivation '/nix/store/pw0r1v1sdrjkixfqw6srwpnsq39jrrdb-example-1.2.3-npm-deps.drv':\n" +
		"         specified: " + oldHash + "\n" +
		"            got:    " + gotHash + "\n"

	nomMismatch = "\x1b[31;1merror:\x1b[0m \x1b[35;1m\x1b[0mhash mismatch in fixed-output derivation '\x1b[35;1m/nix/store/pw0r1v1sdrjkixfqw6srwpnsq39jrrdb-example-1.2.3-npm-deps.drv\x1b[0m':\n" +
		"         specified: \x1b[35;1m" + oldHash + "\x1b[0m\n" +
		"            got:    \x1b[35;1m" + gotHash + "\x1b[0m\x1b[0m\n" +
		"┃ \x1b[31;1merror:\x1b[0m hash mismatch in fixed-output derivation '\x1b[35;1m/nix/store/pw0r1v1sdrjkixfqw6srwpnsq39jrrdb-example-1.2.3-npm-deps.drv\x1b[0m':\n" +
		"┃          specified: \x1b[35;1m" + oldHash + "\x1b[0m\n" +
		"┃             got:    \x1b[35;1m" + gotHash + "\x1b[0m\x1b[0m\n"
)

func TestHashMismatches(t *testing.T) {
	want := []hashMismatch{{drv: "example-1.2.3-npm-deps", specified: oldHash, got: gotHash}}
	for name, out := range map[string]string{"nix": plainMismatch, "nom": nomMismatch} {
		if got := hashMismatches(out); !slices.Equal(got, want) {
			t.Errorf("%s: hashMismatches = %+v, want %+v", name, got, want)
		}
	}
	for _, out := range []string{"", "error: builder for '/nix/store/x.drv' failed\n   got: nothing\n"} {
		if got := hashMismatches(out); len(got) != 0 {
			t.Errorf("hashMismatches(%q) = %+v, want none", out, got)
		}
	}
}

func TestMarkerMatches(t *testing.T) {
	for _, c := range []struct {
		marker, drv string
		want        bool
	}{
		{"example-npm-deps", "example-npm-deps", true},
		{"example-npm-deps", "example-1.2.3-npm-deps", true},
		{"example-npm-deps", "example-v1.2.3-npm-deps", true},
		{"example-npm-deps", "example-0.1.102-beta.1-npm-deps", true},
		{"example-npm-deps", "example-0-unstable-2026-01-02-npm-deps", true},
		{"example", "example-1.2.3", true},
		{"example-1.2.3-npm-deps", "example-1.2.3-npm-deps", true},
		{"example-npm-deps", "other-example-1.2.3-npm-deps", false},
		{"example-npm-deps", "example-cli-1.2.3-npm-deps", false},
		{"example", "example-1.2.3-npm-deps", false},
		{"python-env", "python3-env", false},
	} {
		if got := markerMatches(c.marker, c.drv); got != c.want {
			t.Errorf("markerMatches(%q, %q) = %v, want %v", c.marker, c.drv, got, c.want)
		}
	}
}

func TestRewriteMarkedHash(t *testing.T) {
	const marker = "# piste: hash-for example-npm-deps"
	for _, c := range []struct{ name, line, want string }{
		{"SRI", "  npmDepsHash = \"" + oldHash + "\";  " + marker, "  npmDepsHash = \"" + gotHash + "\";  " + marker},
		{"other strings and comments kept",
			"\tx = f { a = \"b\"; hash = \"" + oldHash + "\"; }; /* \"c\" */ " + marker + " (was \"" + oldHash + "\")\r",
			"\tx = f { a = \"b\"; hash = \"" + gotHash + "\"; }; /* \"c\" */ " + marker + " (was \"" + oldHash + "\")\r"},
		{"empty", "hash = \"\"; " + marker, "hash = \"" + gotHash + "\"; " + marker},
		{"base32", "sha256 = \"0000000000000000000000000000000000000000000000000000\"; " + marker, "sha256 = \"" + gotHash + "\"; " + marker},
	} {
		got, ok := rewriteHash(c.line, gotHash)
		if !ok || got != c.want {
			t.Errorf("%s: rewriteHash = %q, %v; want %q", c.name, got, ok, c.want)
		}
	}
	for name, line := range map[string]string{
		"no quoted hash": "hash = lib.fakeHash; " + marker,
		"two hashes":     "a = \"" + oldHash + "\"; b = \"" + oldHash + "\"; " + marker,
		"commented out":  "  # hash = \"" + oldHash + "\"; " + marker,
	} {
		if got, ok := rewriteHash(line, gotHash); ok {
			t.Errorf("%s: rewriteHash rewrote %q", name, got)
		}
	}
}

// A derivation's own build log can say anything: only nix's error counts,
// and only a well-formed hash is ever written into a .nix file.
func TestHashMismatchesForged(t *testing.T) {
	forged := func(prefix, got string) string {
		return prefix + "error: hash mismatch in fixed-output derivation '/nix/store/pw0r1v1sdrjkixfqw6srwpnsq39jrrdb-example-npm-deps.drv':\n" +
			prefix + "         specified: " + oldHash + "\n" +
			prefix + "            got:    " + got + "\n"
	}
	for name, out := range map[string]string{
		"nom's log prefix":     forged("example> ", gotHash),
		"nix's log tail":       forged("       > ", gotHash),
		"interpolation":        forged("", "${builtins.currentTime}"),
		"interpolation after":  forged("", gotHash+"${builtins.currentTime}"),
		"closing quote":        forged("", `sha256-AAAA";x="`),
		"short hash":           forged("", "sha256-AAAA"),
		"trailing on the line": forged("", gotHash+" x"),
	} {
		if got := hashMismatches(out); len(got) != 0 {
			t.Errorf("%s: hashMismatches = %+v, want none", name, got)
		}
	}
}
