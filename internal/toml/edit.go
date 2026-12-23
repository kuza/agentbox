package toml

import (
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"
)

// Edit is a change of one key in a flat settings file of the kind config
// (config.toml, env/<repo>.toml), for the save of agentbox setup
// (internal/setupmenu).
type Edit struct {
	Key   string
	Value string
	// Unset: comment out the line of the key, and set no value.
	Unset bool
	// Name: the name of the file in messages, for a work copy.
	Name string
	// Lists: the keys outside the schema that take a list (the list
	// settings of the modules).
	Lists []string
	// TrueWhenUnset: the bool keys that are true when they are not set.
	// For another bool key, the value 0 unsets the key.
	TrueWhenUnset []string
}

// Refused is an edit that SetLine does not make. The message says why.
type Refused struct{ Message string }

func (e *Refused) Error() string { return e.Message }

// The white space of bash ([[:space:]] in the C locale).
const space = `[ \t\n\x0b\f\r]`

var intValue = regexp.MustCompile(`^(0|[1-9][0-9]*)$`)

// SetLine gives the file at path with one key changed, line by line. The
// other lines stay as they are, with their comments. changed is false
// when there is nothing to change: the key is not set, and the edit
// unsets it.
//
//   - The type comes from the schema. A list is an array of the words of
//     the value, split at spaces and commas. An int is digits. A bool is
//     true for 1, and false for 0 (see Edit.TrueWhenUnset).
//   - A key outside the schema is a setting of a module. A key in
//     Edit.Lists is an array. Another key of a module keeps the form of
//     its line in the file, or of its "#KEY = value" example line: an
//     array, a number, or a string.
//   - A new value goes on the line of the key, and keeps the comment after
//     the old value. A key with no line takes the place of its example
//     line, or goes at the end.
//
// A *Refused error is an edit that it cannot make. The causes are a value
// of the wrong type, a value on more than one line in the file, and a line
// that it does not understand. Another error is a failure, also for a file
// with errors. The caller reads the result back before it uses it.
//
// It reads the file one time: the reader and the edit see the same bytes.
func SetLine(schemaPath, path string, e Edit) (out []byte, changed bool, err error) {
	raw, err := os.ReadFile(schemaPath)
	if err != nil {
		return nil, false, err
	}
	schema, err := parse(raw)
	if err != nil {
		return nil, false, fmt.Errorf("the schema %s: %w", schemaPath, err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, false, err
	}
	r := &reader{schema: schema, kind: "config", statement: map[int]bool{}}
	if err := r.read(data); err != nil {
		return nil, false, err
	}
	lines := map[string][2]int{}
	for _, rec := range r.result() {
		if rec.Type == "error" {
			return nil, false, fmt.Errorf("%s: the file has errors", path)
		}
		lines[rec.Key] = [2]int{rec.Line, rec.End}
	}
	return setLine(schema, path, data, lines, e)
}

// setLine makes the edit of SetLine on data, with the lines of the values
// that the reader gave (key -> start and end line).
func setLine(schema *table, path string, data []byte, lines map[string][2]int, e Edit) ([]byte, bool, error) {
	typ := ""
	if v := schema.get(e.Key); v != nil && v.kind == kindTable {
		if t := v.table.get("type"); t != nil && t.kind == kindString {
			typ = t.str
		}
	}
	unset := e.Unset
	if typ == "bool" && e.Value == "0" && !slices.Contains(e.TrueWhenUnset, e.Key) {
		unset = true
	}
	// The lines as mapfile of bash reads them: a "\r" stays.
	rows := strings.Split(string(data), "\n")
	if rows[len(rows)-1] == "" {
		rows = rows[:len(rows)-1]
	}
	// The line of the key, or its first example line, such as
	// "#AB_TRIVY = true": the value starts as a TOML value does. A comment
	// in words does not count.
	at, end, form := 0, 0, ""
	key := regexp.QuoteMeta(e.Key)
	if l, ok := lines[e.Key]; ok {
		at, end = l[0], l[1]
		if at < 1 || end < at || end > len(rows) {
			return nil, false, fmt.Errorf("%s: the lines %d to %d of %s are not in the file", path, at, end, e.Key)
		}
		form = afterEquals(rows[at-1])
	} else {
		example := regexp.MustCompile(`^#` + space + `*` + key + space + `*=` + space + `*(["'\[0-9]|true|false)`)
		for i, row := range rows {
			if example.MatchString(row) {
				at, form = i+1, afterEquals(row)
				break
			}
		}
	}
	// A setting of a module keeps the form of that line.
	if typ == "" {
		form = strings.TrimLeft(form, " \t\n\x0b\f\r")
		if strings.HasPrefix(form, "[") || slices.Contains(e.Lists, e.Key) {
			typ = "list"
		} else if regexp.MustCompile(`^[0-9]+(`+space+`|$)`).MatchString(form) && intValue.MatchString(e.Value) {
			typ = "int"
		}
	}
	text := ""
	if !unset {
		switch typ {
		case "list":
			// As "read -ra" of bash: the first line, split at spaces and
			// tabs, after each comma became a space.
			first, _, _ := strings.Cut(e.Value, "\n")
			var items []string
			for _, w := range strings.FieldsFunc(strings.ReplaceAll(first, ",", " "), func(r rune) bool {
				return r == ' ' || r == '\t'
			}) {
				items = append(items, configString(w))
			}
			text = "[" + strings.Join(items, ", ") + "]"
		case "int":
			if !intValue.MatchString(e.Value) {
				return nil, false, &Refused{fmt.Sprintf("error: %s: '%s' is not a whole number", e.Key, e.Value)}
			}
			text = e.Value
		case "bool":
			switch e.Value {
			case "1":
				text = "true"
			case "0":
				text = "false"
			default:
				return nil, false, &Refused{fmt.Sprintf("error: %s: '%s' is not 1 or 0", e.Key, e.Value)}
			}
		default:
			text = configString(e.Value)
		}
		text = e.Key + " = " + text
	}
	if _, ok := lines[e.Key]; ok {
		if at != end {
			return nil, false, &Refused{fmt.Sprintf("error: %s:%d: the value of %s is on more than one line (to line %d). Change it in the file.",
				e.Name, at, e.Key, end)}
		}
		old := rows[at-1]
		if !regexp.MustCompile(`^` + space + `*` + key + space + `*=`).MatchString(old) {
			return nil, false, &Refused{fmt.Sprintf("error: %s:%d: agentbox does not understand this line of %s. Change it in the file.",
				e.Name, at, e.Key)}
		}
		if unset {
			text = "#" + old
		} else {
			text += valueComment(afterEquals(old))
		}
	} else if unset {
		return nil, false, nil
	}
	var b strings.Builder
	for i, row := range rows {
		if i+1 == at {
			row = text
		}
		b.WriteString(row + "\n")
	}
	if at == 0 {
		b.WriteString(text + "\n")
	}
	return []byte(b.String()), true, nil
}

// afterEquals gives the text after the first "=" of a line, or the line
// when it has no "=".
func afterEquals(row string) string {
	if _, v, ok := strings.Cut(row, "="); ok {
		return v
	}
	return row
}

// configString gives value as a TOML basic string: in double quotes, with
// \ and " escaped.
func configString(value string) string {
	return `"` + strings.ReplaceAll(strings.ReplaceAll(value, `\`, `\\`), `"`, `\"`) + `"`
}

// valueComment gives the comment after a value, with the spaces before
// it: the text from the first # outside a string. rest is the text after
// the = of a line that the reader read, so its strings are closed.
func valueComment(rest string) string {
	var quote byte
	for i := 0; i < len(rest); i++ {
		c := rest[i]
		switch {
		case quote != 0:
			if quote == '"' && c == '\\' {
				i++
			} else if c == quote {
				quote = 0
			}
		case c == '"' || c == '\'':
			quote = c
		case c == '#':
			before := rest[:i]
			spaces := before[len(strings.TrimRight(before, " \t\n\x0b\f\r")):]
			return spaces + rest[i:]
		}
	}
	return ""
}
