package release

import (
	"regexp"
	"strings"
)

// A version inside a tag: X.Y or X.Y.Z, without leading zeros (so a date,
// v2026.01.02, isn't one). A lone number isn't either: v4 is usually a tag
// that moves with its releases.
const tagVersion = `(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){1,2}`

var (
	tagVersionRe = regexp.MustCompile(`^` + tagVersion + `$`)
	// A pre-release first: v1.0.0-rc.1.2 is not 1.2 with a long prefix.
	preReleaseTag = regexp.MustCompile(`^(|.*?[^0-9.])((?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*))[-.]?(?:alpha|beta|rc|pre|dev|next|canary|nightly|a|b)(?:[-.]?\d.*)?$`)
	stableTag     = regexp.MustCompile(`^(|.*[^0-9.])(` + tagVersion + `)$`)
)

// splitTag is a version tag's prefix ("v", "skill-v", "") and version; pre
// says it names a pre-release of that version.
func splitTag(tag string) (prefix string, v Version, pre, ok bool) {
	m := preReleaseTag.FindStringSubmatch(tag)
	if pre = m != nil; !pre {
		if m = stableTag.FindStringSubmatch(tag); m == nil {
			return "", Version{}, false, false
		}
	}
	v, ok = tagVersionOf(m[2])
	return m[1], v, pre, ok
}

func tagVersionOf(s string) (Version, bool) {
	if !tagVersionRe.MatchString(s) {
		return Version{}, false
	}
	if strings.Count(s, ".") == 1 {
		s += ".0"
	}
	return ParseVersion("v" + s)
}

// NewestTag is the tag to move to from current: the highest version among
// tags with current's own prefix (v…, skill-v…, or none), majors included and
// pre-releases skipped. It is current when nothing is newer, and false when
// current isn't a version tag (a branch, a commit, a moving tag like v4), so
// there is nothing to compare.
func NewestTag(current string, tags []string) (string, bool) {
	prefix, best, pre, ok := splitTag(current)
	if !ok {
		return "", false
	}
	newest := current
	for _, t := range tags {
		rest, has := strings.CutPrefix(t, prefix)
		if !has {
			continue
		}
		v, isVersion := tagVersionOf(rest)
		// A pre-release moves to its own release too.
		if isVersion && (best.Less(v) || (pre && v == best)) {
			newest, best, pre = t, v, false
		}
	}
	return newest, true
}

// IsVersionTag: tag is a release's (vX.Y.Z, X.Y, with any prefix), not a
// pre-release's.
func IsVersionTag(tag string) bool {
	_, _, pre, ok := splitTag(tag)
	return ok && !pre
}
