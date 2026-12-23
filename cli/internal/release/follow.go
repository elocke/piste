package release

import (
	"regexp"
	"slices"
	"strings"
)

// An input of an overlay's flake.nix follows its source's releases when the
// line of its url is marked:
//
//	inputs.example.url = "github:example/example/v1.0.0"; # piste: follow-releases
//
// The url is one of the forms ReadPin reads, naming a tag in one of tagForms.
var (
	followMarker = regexp.MustCompile(`#[ \t]*piste:[ \t]*follow-releases(?:[^A-Za-z0-9_-]|$)`)
	// An input's url or block, at the start of its line.
	inputDecl = regexp.MustCompile(`(?m)^[ \t]*(?:inputs\.)?([A-Za-z_][A-Za-z0-9_'-]*)[ \t]*(?:\.url[ \t]*=|=[ \t]*\{)`)
	// A commit or content hash in the url, which a new tag would contradict.
	fixedURL = regexp.MustCompile(`[?&](?:rev|narHash)=`)
)

// Followed is an input marked to follow its source's releases.
type Followed struct {
	Input  string // "" when the marked line holds no input's url that can be read
	Line   int    // the marked line, from 1
	URL    string // the url as written
	Source string // where git finds its tags; "" when URL names no version tag
	Tag    string // the tag URL names
}

// FollowedInputs are the marked inputs of an overlay's flake.nix, in its
// order. The engine's own input isn't one: its pin moves with the checkout.
func FollowedInputs(flakeNix string) []Followed {
	var found []Followed
	start := 0
	for i, line := range strings.SplitAfter(flakeNix, "\n") {
		end := start + len(line)
		if followMarker.MatchString(line) && !strings.HasPrefix(strings.TrimSpace(line), "#") {
			f := Followed{Line: i + 1}
			f.Input, f.URL = inputAt(flakeNix, start, end)
			f.Source, f.Tag = tagSource(f.URL)
			if f.Input != Input {
				found = append(found, f)
			}
		}
		start = end
	}
	return found
}

// inputAt is the input whose url is in flakeNix[start:end], and that url.
func inputAt(flakeNix string, start, end int) (input, url string) {
	var seen []string
	for _, m := range inputDecl.FindAllStringSubmatch(flakeNix[:end], -1) {
		if slices.Contains(seen, m[1]) {
			continue
		}
		seen = append(seen, m[1])
		if u, at, _, ok := urlAt(flakeNix, urlForms(m[1])); ok && start <= at && at < end {
			return m[1], u
		}
	}
	return "", ""
}

// tagSource is the version tag url names and the git URL its tags are at,
// both "" when it names none.
func tagSource(url string) (source, tag string) {
	before, ref, _, ok := splitURL(url)
	if !ok || fixedURL.MatchString(url) {
		return "", ""
	}
	if _, ok := NewestTag(ref, nil); !ok {
		return "", ""
	}
	if repo, ok := strings.CutPrefix(before, "github:"); ok {
		return "https://github.com/" + strings.TrimSuffix(repo, "/"), ref
	}
	source, _, _ = strings.Cut(strings.TrimPrefix(before, "git+"), "?")
	return source, ref
}

// MoveInput rewrites the tag a Followed input's url names to tag, leaving the
// rest of flakeNix as it is; false (and flakeNix unchanged) when the url
// isn't in one of tagForms.
func MoveInput(flakeNix, input, tag string) (string, bool) {
	return moveURL(flakeNix, urlForms(input), tag)
}
