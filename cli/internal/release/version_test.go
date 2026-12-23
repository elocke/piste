package release

import "testing"

func TestLatest(t *testing.T) {
	if got := Latest([]string{"v0.1.0", "v0.2.0", "v0.10.0", "v1.0.0-rc1", "nightly", "v0.9.9"}); got != "v0.10.0" {
		t.Errorf("Latest = %q, want v0.10.0 (numeric order, pre-releases skipped)", got)
	}
	if got := Latest(nil); got != "" {
		t.Errorf("no tags: %q", got)
	}
	if got := Latest([]string{"v2.0.0-beta", "latest"}); got != "" {
		t.Errorf("no release tag: %q", got)
	}
}

func TestParseVersion(t *testing.T) {
	v, ok := ParseVersion("v1.20.3")
	if !ok || v != (Version{1, 20, 3}) || v.String() != "v1.20.3" {
		t.Errorf("ParseVersion(v1.20.3) = %v, %v", v, ok)
	}
	for _, bad := range []string{"1.2.3", "v1.2", "v1.2.3-rc1", "v1.2.3 ", ""} {
		if _, ok := ParseVersion(bad); ok {
			t.Errorf("ParseVersion(%q) is a release", bad)
		}
	}
	if !(Version{0, 9, 9}).Less(Version{0, 10, 0}) || (Version{1, 0, 0}).Less(Version{0, 99, 99}) || (Version{0, 1, 0}).Less(Version{0, 1, 0}) {
		t.Error("Less isn't numeric by major, minor, patch")
	}
}

func TestNewestTag(t *testing.T) {
	for _, c := range []struct {
		name, current string
		tags          []string
		want          string
		ok            bool
	}{
		{"newer, numerically", "v1.9.0", []string{"v1.9.0", "v1.10.0", "v1.2.0"}, "v1.10.0", true},
		{"a major is taken", "v1.3.2", []string{"v1.3.2", "v1.4.0", "v2.0.0"}, "v2.0.0", true},
		{"pre-releases are skipped", "v1.0.0", []string{"v1.0.0", "v1.1.0-rc.1", "v2.0.0-beta", "v2.0.0-beta.1.0", "v1.1.0rc1"}, "v1.0.0", true},
		{"the prefix is kept", "skill-v4.8.0", []string{"skill-v4.8.0", "v9.0.0", "cli-v5.0.0", "skill-v4.9.1", "9.0.0"}, "skill-v4.9.1", true},
		{"v doesn't take another prefix", "v1.0.0", []string{"v1.0.0", "skill-v4.9.1", "2.0.0"}, "v1.0.0", true},
		{"no prefix", "1.2.3", []string{"1.2.3", "1.3.0", "v2.0.0"}, "1.3.0", true},
		{"a prefix with digits and slashes", "pkg2/v1.0.0", []string{"pkg2/v1.1.0", "pkg3/v2.0.0"}, "pkg2/v1.1.0", true},
		{"two parts", "v1.2", []string{"v1.2", "v1.3", "v1.3.1"}, "v1.3.1", true},
		{"a moving major tag is not a version", "v1.2.0", []string{"v1.2.0", "v3"}, "v1.2.0", true},
		{"nor is a date", "v1.2.0", []string{"v1.2.0", "v20260102", "v2026.01.02"}, "v1.2.0", true},
		{"the same version keeps its spelling", "v1.2", []string{"v1.2.0", "v1.2"}, "v1.2", true},
		{"never down", "v2.0.0", []string{"v1.9.0"}, "v2.0.0", true},
		{"a pre-release moves to its release", "v1.0.0-rc.1", []string{"v1.0.0-rc.1", "v1.0.0-rc.2", "v1.0.0"}, "v1.0.0", true},
		{"but not below it", "v2.0.0-rc.1", []string{"v1.9.0", "v2.0.0-rc.2"}, "v2.0.0-rc.1", true},
		{"an old calendar tag isn't above semver", "v0.23.0", []string{"v0.23.0", "v2026.9.24"}, "v0.23.0", true},
		{"semver moves only among semver", "v0.23.0", []string{"v2026.9.24", "v0.23.0", "v0.24.0"}, "v0.24.0", true},
		{"calendar ignores semver", "v2026.9.24", []string{"v2026.9.24", "v0.23.0", "v3.0.0"}, "v2026.9.24", true},
		{"calendar moves to newer calendar, into a new year", "v2026.9.24", []string{"v2026.9.24", "v2026.10.1", "v2027.1.0", "v9.0.0"}, "v2027.1.0", true},
		{"semver majors 0, 1, 2", "v0.9.0", []string{"v1.0.0", "v2.0.0", "v2026.1.1"}, "v2.0.0", true},
		{"the scheme counts within a prefix", "skill-v1.0.0", []string{"skill-v1.1.0", "skill-v2026.9.24", "v1.2.0"}, "skill-v1.1.0", true},
		{"a calendar pre-release is still skipped", "v2026.9.24", []string{"v2027.1.0-rc.1"}, "v2026.9.24", true},
		{"a semver pre-release doesn't move to calendar", "v1.0.0-rc.1", []string{"v2026.9.24", "v1.0.0"}, "v1.0.0", true},
		{"a branch", "main", []string{"v1.0.0"}, "", false},
		{"a moving tag", "v4", []string{"v4", "v5"}, "", false},
		{"a commit", "0000000000000000000000000000000000000000", []string{"v1.0.0"}, "", false},
	} {
		if got, ok := NewestTag(c.current, c.tags); got != c.want || ok != c.ok {
			t.Errorf("%s: NewestTag(%q) = %q, %v; want %q, %v", c.name, c.current, got, ok, c.want, c.ok)
		}
	}
}
