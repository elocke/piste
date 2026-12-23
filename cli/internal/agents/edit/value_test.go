package edit

import (
	"errors"
	"strings"
	"testing"
)

const valueDoc = "# ref = \"v1.0.0\" in a comment\r\n" + `[[skill]]
name    = "one"
ref     = "v1.0.0"   # keep me
note    = """
[[skill]]
name = "two"
ref = "v1.0.0"
"""

  [[ skill ]]
  "ref" = 'v1.0.0'
  name = "two"

[skill.extra]
ref = "v1.0.0"

[[claude.marketplace]]
name = "one"
ref  = "v1.0.0"

[[mcp]]
name = "srv"
args = [
  "-y", # yes
  "@example/srv@1.0.0",
]
`

func TestSetTOMLValue(t *testing.T) {
	for _, c := range []struct {
		name      string
		table     []string
		key       string
		field     string
		old, new  string
		was, want string // the only bytes that differ
	}{
		{"a comment and the spacing stay", []string{"skill"}, "one", "ref", "v1.0.0", "v2.0.0",
			`ref     = "v1.0.0"   # keep me`, `ref     = "v2.0.0"   # keep me`},
		{"a literal string, set before its name", []string{"skill"}, "two", "ref", "v1.0.0", "v2.0.0",
			`"ref" = 'v1.0.0'`, `"ref" = 'v2.0.0'`},
		{"a dotted table of the same name", []string{"claude", "marketplace"}, "one", "ref", "v1.0.0", "v2.0.0",
			"ref  = \"v1.0.0\"\n\n[[mcp]]", "ref  = \"v2.0.0\"\n\n[[mcp]]"},
		{"an array element", []string{"mcp"}, "srv", "args", "@example/srv@1.0.0", "@example/srv@1.1.0",
			`"@example/srv@1.0.0",`, `"@example/srv@1.1.0",`},
	} {
		got, err := SetTOMLValue(valueDoc, c.table, "name", c.key, c.field, c.old, c.new)
		if err != nil {
			t.Errorf("%s: %v", c.name, err)
			continue
		}
		if want := strings.Replace(valueDoc, c.was, c.want, 1); got != want {
			t.Errorf("%s: got\n%s", c.name, got)
		}
	}
	for _, c := range []struct{ name, doc, key, old string }{
		{"no such item", valueDoc, "three", "v1.0.0"},
		{"another value", valueDoc, "one", "v0.9.0"},
		{"an inline table", `skill = [{ name = "one", ref = "v1.0.0" }]`, "one", "v1.0.0"},
	} {
		if got, err := SetTOMLValue(c.doc, []string{"skill"}, "name", c.key, "ref", c.old, "v2.0.0"); !errors.Is(err, ErrNotFound) || got != c.doc {
			t.Errorf("%s: err %v, changed %v", c.name, err, got != c.doc)
		}
	}
}
