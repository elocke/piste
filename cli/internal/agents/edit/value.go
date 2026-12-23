package edit

import (
	"fmt"
	"slices"
	"strings"

	"github.com/pelletier/go-toml/v2/unstable"
)

// SetTOMLValue replaces one string in a hand-written TOML document and keeps
// every other byte: in the [[table]] whose keyField is key, the value of
// field (or the element of its array) that equals old becomes new, in the
// quotes it had. ErrNotFound (and doc unchanged) when there is no such
// string, or it is written with escapes or in an inline table.
func SetTOMLValue(doc string, table []string, keyField, key, field, old, new string) (string, error) {
	var p unstable.Parser
	p.Reset([]byte(doc))
	var at *unstable.Range // old's quoted string in the current table
	in, ours := false, false
	found := func() (string, bool) {
		if !ours || at == nil {
			return "", false
		}
		start, end := int(at.Offset), int(at.Offset+at.Length)
		inner := strings.Index(doc[start:end], old)
		if inner < 0 {
			return "", false
		}
		start += inner
		return doc[:start] + new + doc[start+len(old):], true
	}
	for p.NextExpression() {
		e := p.Expression()
		switch e.Kind {
		case unstable.Table, unstable.ArrayTable:
			if out, ok := found(); ok {
				return out, nil
			}
			in, ours, at = e.Kind == unstable.ArrayTable && slices.Equal(keyParts(e), table), false, nil
		case unstable.KeyValue:
			k := keyParts(e)
			if !in || len(k) != 1 {
				continue
			}
			v := e.Value()
			if k[0] == keyField {
				ours = v.Kind == unstable.String && string(v.Data) == key
			}
			if k[0] != field {
				continue
			}
			vals := []*unstable.Node{v}
			if v.Kind == unstable.Array {
				vals = nil
				for it := v.Children(); it.Next(); {
					vals = append(vals, it.Node())
				}
			}
			for _, n := range vals {
				if n.Kind == unstable.String && string(n.Data) == old {
					r := n.Raw
					at = &r
					break
				}
			}
		}
	}
	if err := p.Error(); err != nil {
		return doc, err
	}
	if out, ok := found(); ok {
		return out, nil
	}
	return doc, fmt.Errorf("%w: %s %q in [[%s]] %q", ErrNotFound, field, old, strings.Join(table, "."), key)
}

func keyParts(e *unstable.Node) []string {
	var parts []string
	for it := e.Key(); it.Next(); {
		parts = append(parts, string(it.Node().Data))
	}
	return parts
}
