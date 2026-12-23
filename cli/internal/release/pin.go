package release

import (
	"os/exec"
	"regexp"
	"strings"
)

// Input is the overlay input that pins the engine.
const Input = "piste"

// An input's url, as an overlay's flake.nix writes it: `inputs.piste.url = "…"`
// (or `piste.url` inside `inputs = { … }`), or the block form
// `piste = { …; url = "…"; }`, whose url may follow a block of its own
// (`inputs = { … };`) but isn't read from inside one. Each starts its line,
// so another input's `inputs.piste.follows` and a commented line never
// match.
func urlForms(input string) []*regexp.Regexp {
	name := `(?m)^[ \t]*(?:inputs\.)?` + regexp.QuoteMeta(input)
	return []*regexp.Regexp{
		regexp.MustCompile(name + `\.url[ \t]*=[ \t]*"([^"]*)"`),
		regexp.MustCompile(name + `[ \t]*=[ \t]*\{(?:(?:[^{}]|\{[^{}]*\})*?[\s;])?url[ \t]*=[ \t]*"([^"]*)"`),
	}
}

var (
	pinForms = urlForms(Input)
	// pinBlock opens the engine input's block form, whatever it holds.
	pinBlock = regexp.MustCompile(`(?m)^[ \t]*(?:inputs\.)?` + Input + `[ \t]*=[ \t]*\{`)
)

// The two forms a url names a tag in, the ones piste init writes
// (overlay.EngineRef): github:<owner>/<repo>/<tag> and
// git+<url>?ref=refs/tags/<tag>.
var tagForms = []*regexp.Regexp{
	regexp.MustCompile(`^(github:[^/?]+/[^/?]+/)([^?#]+)()$`),
	regexp.MustCompile(`^(git\+[^?]+\?(?:[^#]*&)?ref=refs/tags/)([^&#]+)((?:&[^#]*)?)$`),
}

// splitURL is the tag (or, in a github: url, any ref) url names, and what is
// around it.
func splitURL(url string) (before, ref, after string, ok bool) {
	for _, re := range tagForms {
		if m := re.FindStringSubmatch(url); m != nil {
			return m[1], m[2], m[3], true
		}
	}
	return "", "", "", false
}

// urlAt is an input's URL and where it sits in flakeNix ([start, end)).
func urlAt(flakeNix string, forms []*regexp.Regexp) (url string, start, end int, ok bool) {
	for _, re := range forms {
		if m := re.FindStringSubmatchIndex(flakeNix); m != nil {
			return flakeNix[m[2]:m[3]], m[2], m[3], true
		}
	}
	return "", 0, 0, false
}

// ReadPin is the URL of the engine input in an overlay's flake.nix.
func ReadPin(flakeNix string) (string, bool) {
	url, _, _, ok := urlAt(flakeNix, pinForms)
	return url, ok
}

// Unreadable: flakeNix declares the engine input as a block, but not with a
// url ReadPin can find (attributes instead of a url, a url that isn't a
// string), so its pin can't be read or moved.
func Unreadable(flakeNix string) bool {
	_, ok := ReadPin(flakeNix)
	return !ok && pinBlock.MatchString(flakeNix)
}

// PinTag is the release a pin URL names, "" when it names none (a rev, a
// branch, the default branch, a pre-release).
func PinTag(url string) string {
	_, tag, _, _ := splitURL(url)
	if _, ok := ParseVersion(tag); !ok {
		return ""
	}
	return tag
}

// MovePin rewrites the pin's release to tag, leaving the rest of flakeNix as
// it is; false (and flakeNix unchanged) when the pin isn't a release.
func MovePin(flakeNix, tag string) (string, bool) {
	if url, ok := ReadPin(flakeNix); !ok || PinTag(url) == "" {
		return flakeNix, false
	}
	return moveURL(flakeNix, pinForms, tag)
}

// moveURL rewrites the tag in an input's URL, and nothing else; false (and
// flakeNix unchanged) when its URL names none.
func moveURL(flakeNix string, forms []*regexp.Regexp, tag string) (string, bool) {
	url, start, end, ok := urlAt(flakeNix, forms)
	if !ok {
		return flakeNix, false
	}
	before, _, after, ok := splitURL(url)
	if !ok {
		return flakeNix, false
	}
	return flakeNix[:start] + before + tag + after + flakeNix[end:], true
}

// HeadRelease is the release tag at repo's HEAD, "" for none. A release
// commit can also carry the pre-release that became it, so this is the
// highest release among HEAD's tags, not whichever `git describe` picks.
func HeadRelease(repo string) string {
	out, err := exec.Command("git", "-C", repo, "tag", "--points-at", "HEAD").Output()
	if err != nil {
		return ""
	}
	return Latest(strings.Fields(string(out)))
}
