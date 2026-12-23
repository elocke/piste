package release

import (
	"reflect"
	"strings"
	"testing"
)

const followNix = `{
  inputs = {
    piste.url = "github:example/piste/v0.1.0"; # piste: follow-releases
    a.url = "github:example/a/v1.0.0"; # piste: follow-releases
    plain.url = "github:example/plain/v1.0.0"; # follow-releases by hand
    # old.url = "github:example/old/v1.0.0"; # piste: follow-releases
    b = {
      inputs = { nixpkgs.follows = "nixpkgs"; };
      flake = false;
      url = "git+ssh://git@example.com/b.git?ref=refs/tags/b-v1.2&dir=nix"; # piste: follow-releases
    };
    c = { url = "git+file:///x/c.git?ref=refs/tags/1.0"; flake = false; }; #piste: follow-releases, until 2.0
    branch.url = "github:example/branch/main"; # piste: follow-releases
    none.url = "github:example/none"; # piste: follow-releases
    fixed.url = "git+file:///x/d.git?ref=refs/tags/v1.0.0&rev=abc"; # piste: follow-releases
    d.inputs.e.url = "github:example/e/v1.0.0"; # piste: follow-releases
  };
}
`

func TestFollowedInputs(t *testing.T) {
	want := []Followed{
		{"a", 4, "github:example/a/v1.0.0", "https://github.com/example/a", "v1.0.0"},
		{"b", 10, "git+ssh://git@example.com/b.git?ref=refs/tags/b-v1.2&dir=nix", "ssh://git@example.com/b.git", "b-v1.2"},
		{"c", 12, "git+file:///x/c.git?ref=refs/tags/1.0", "file:///x/c.git", "1.0"},
		{"branch", 13, "github:example/branch/main", "", ""},
		{"none", 14, "github:example/none", "", ""},
		{"fixed", 15, "git+file:///x/d.git?ref=refs/tags/v1.0.0&rev=abc", "", ""},
		{"", 16, "", "", ""},
	}
	if got := FollowedInputs(followNix); !reflect.DeepEqual(got, want) {
		t.Errorf("FollowedInputs =\n%+v\nwant\n%+v", got, want)
	}
}

// Only the tag changes: the comment, the spacing, the url's other parameters
// and an unmarked input on the same tag stay.
func TestMoveInput(t *testing.T) {
	for input, c := range map[string]struct{ old, tag, want string }{
		"a": {`example/a/v1.0.0"`, "v2.0.0", `example/a/v2.0.0"`},
		"b": {`tags/b-v1.2&dir=nix"`, "b-v1.10", `tags/b-v1.10&dir=nix"`},
	} {
		got, ok := MoveInput(followNix, input, c.tag)
		if want := strings.Replace(followNix, c.old, c.want, 1); !ok || got != want {
			t.Errorf("MoveInput(%s) = %v\n%s\nwant\n%s", input, ok, got, want)
		}
	}
	for _, input := range []string{"none", "missing"} {
		if got, ok := MoveInput(followNix, input, "v2.0.0"); ok || got != followNix {
			t.Errorf("MoveInput(%s) moved: %v", input, ok)
		}
	}
}
