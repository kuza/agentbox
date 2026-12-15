// Package toml reads the description and settings files of agentbox with
// their schemas (lib/toml-schema/<kind>.toml). Read gives the records that
// the bash scripts read (lib/toml.sh, toml_load). SetLine edits one line
// of a flat settings file (edit.go), and ConvertOld converts an old file
// of agentbox v0.1.x (convert.go).
//
// The rules and the records are those of the Python reader of agentbox
// v0.5.0 (lib/toml-reader.py of that release). The golden cases of
// tests/toml show the results. These things changed:
//
//   - The message of a syntax error comes from the TOML parser of Go. The
//     kind and the line of an error stay the same.
//   - The parser reads TOML 1.1, and v0.5.0 read TOML 1.0. Thus an inline
//     table can be on more than one line and end with a comma. A string
//     can have \xHH and \e. A time can have no seconds. v0.5.0 refused
//     these forms as syntax. Now \e and \x1b give control-character, and
//     a time with no seconds gives date.
//   - An integer outside the range of int64 is a syntax error. v0.5.0
//     read an integer of each size.
package toml

import (
	"errors"
	"strconv"
	"strings"

	gotoml "github.com/pelletier/go-toml/v2"
	"github.com/pelletier/go-toml/v2/unstable"
)

// valueKind is the type of a TOML value, as the rules need it.
type valueKind int

const (
	kindString valueKind = iota
	kindInt
	kindBool
	kindFloat
	kindDate // a date, a time, or both, with or without an offset
	kindList
	kindTable
)

// value is a TOML value. A table keeps its keys in the order of the file,
// as a dict of Python does: the order of the errors depends on it.
type value struct {
	kind  valueKind
	str   string
	num   int64
	flag  bool
	list  []*value
	table *table
}

// table is a TOML table with its keys in the order of their first use.
type table struct {
	keys []string
	vals map[string]*value
}

func newTable() *table {
	return &table{vals: map[string]*value{}}
}

func (t *table) get(key string) *value {
	return t.vals[key]
}

func (t *table) set(key string, v *value) {
	if _, ok := t.vals[key]; !ok {
		t.keys = append(t.keys, key)
	}
	t.vals[key] = v
}

// subtable gives the table at key, and makes it when it is missing. For an
// array of tables, it gives the last table, as a TOML header does.
func (t *table) subtable(key string) *table {
	v := t.get(key)
	if v == nil {
		v = &value{kind: kindTable, table: newTable()}
		t.set(key, v)
	}
	if v.kind == kindList && len(v.list) > 0 {
		v = v.list[len(v.list)-1]
	}
	if v.kind != kindTable {
		// The document is valid TOML: this does not occur.
		return newTable()
	}
	return v.table
}

// syntaxError is a document that is not valid TOML.
type syntaxError struct {
	line    int // 0: not known
	message string
}

func (e *syntaxError) Error() string {
	return e.message
}

// validate returns a *syntaxError when data is not valid TOML. The decoder
// of go-toml checks all rules, also keys and tables that are defined twice.
func validate(data []byte) error {
	var m map[string]any
	err := gotoml.Unmarshal(data, &m)
	if err == nil {
		return nil
	}
	var de *gotoml.DecodeError
	if errors.As(err, &de) {
		line, _ := de.Position()
		return &syntaxError{line: line, message: strings.TrimPrefix(de.Error(), "toml: ")}
	}
	return &syntaxError{message: err.Error()}
}

// parse reads a TOML document into a table with ordered keys. The decoder
// checks the document first; the tree then comes from the syntax tree of
// the parser, which has the order of the keys.
func parse(data []byte) (*table, error) {
	if err := validate(data); err != nil {
		return nil, err
	}
	root := newTable()
	cur := root
	var p unstable.Parser
	p.Reset(data)
	for p.NextExpression() {
		e := p.Expression()
		switch e.Kind {
		case unstable.KeyValue:
			setKeyValue(cur, e)
		case unstable.Table:
			cur = root
			for _, k := range keyParts(e) {
				cur = cur.subtable(k)
			}
		case unstable.ArrayTable:
			parts := keyParts(e)
			cur = root
			for _, k := range parts[:len(parts)-1] {
				cur = cur.subtable(k)
			}
			last := parts[len(parts)-1]
			v := cur.get(last)
			if v == nil {
				v = &value{kind: kindList}
				cur.set(last, v)
			}
			t := newTable()
			v.list = append(v.list, &value{kind: kindTable, table: t})
			cur = t
		}
	}
	if err := p.Error(); err != nil {
		return nil, &syntaxError{message: err.Error()}
	}
	return root, nil
}

func keyParts(n *unstable.Node) []string {
	var parts []string
	it := n.Key()
	for it.Next() {
		parts = append(parts, string(it.Node().Data))
	}
	return parts
}

// setKeyValue sets a key = value line (or a pair of an inline table) in t.
// A dotted key makes the tables of its parts.
func setKeyValue(t *table, kv *unstable.Node) {
	parts := keyParts(kv)
	for _, k := range parts[:len(parts)-1] {
		t = t.subtable(k)
	}
	t.set(parts[len(parts)-1], convert(kv.Value()))
}

func convert(n *unstable.Node) *value {
	switch n.Kind {
	case unstable.String:
		return &value{kind: kindString, str: string(n.Data)}
	case unstable.Bool:
		return &value{kind: kindBool, flag: string(n.Data) == "true"}
	case unstable.Integer:
		// Base 0 reads the prefixes 0x, 0o and 0b, and the underscores.
		// The decoder checked the form and the range.
		i, _ := strconv.ParseInt(string(n.Data), 0, 64)
		return &value{kind: kindInt, num: i}
	case unstable.Float:
		return &value{kind: kindFloat}
	case unstable.LocalDate, unstable.LocalTime, unstable.LocalDateTime, unstable.DateTime:
		return &value{kind: kindDate}
	case unstable.Array:
		v := &value{kind: kindList, list: []*value{}}
		it := n.Children()
		for it.Next() {
			if it.Node().Kind != unstable.Comment {
				v.list = append(v.list, convert(it.Node()))
			}
		}
		return v
	case unstable.InlineTable:
		t := newTable()
		it := n.Children()
		for it.Next() {
			if it.Node().Kind == unstable.KeyValue {
				setKeyValue(t, it.Node())
			}
		}
		return &value{kind: kindTable, table: t}
	}
	// The document is valid TOML: this does not occur.
	return &value{kind: kindFloat}
}
