package toml

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

// Record is one record for bash: a value or an error.
//
//   - A value: Key is the key. In the kind manifest, the key is the flat
//     path, such as servers.0.name. Line and End are the lines of the
//     value. Text is the value for bash.
//   - An error: Key is the code of the error, such as syntax or
//     unknown-key. Line and End are the line of the error (0: no line).
//     Text is the message.
type Record struct {
	Type string // "value" or "error"
	Key  string
	Line int
	End  int
	Text string
}

// Fields gives the five fields of the record stream.
func (r Record) Fields() []string {
	return []string{r.Type, r.Key, strconv.Itoa(r.Line), strconv.Itoa(r.End), r.Text}
}

// Read reads the file at path of the kind with the schema at schemaPath.
// A bad file gives its error records only, and no value. The error is for
// a failure of the reader: a schema or a file that it cannot read.
func Read(schemaPath, kind, path string) ([]Record, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return readData(schemaPath, kind, data)
}

// ReadManifest reads the bytes of a manifest (the kind manifest) with the
// schema at schemaPath, as Read does. The Go loader of manifests
// (internal/manifest) reads format 1 with the schema manifest.toml, and
// format 2 with manifest-2.toml.
func ReadManifest(schemaPath string, data []byte) ([]Record, error) {
	return readData(schemaPath, "manifest", data)
}

func readData(schemaPath, kind string, data []byte) ([]Record, error) {
	raw, err := os.ReadFile(schemaPath)
	if err != nil {
		return nil, err
	}
	schema, err := parse(raw)
	if err != nil {
		return nil, fmt.Errorf("the schema %s: %w", schemaPath, err)
	}
	r := &reader{schema: schema, kind: kind, statement: map[int]bool{}}
	if err := r.read(data); err != nil {
		return nil, err
	}
	return r.result(), nil
}

// SchemaKeys gives the keys of the flat schema at schemaPath that have the
// type typ, in the order of the schema.
func SchemaKeys(schemaPath, typ string) (keys []string, err error) {
	raw, err := os.ReadFile(schemaPath)
	if err != nil {
		return nil, err
	}
	schema, err := parse(raw)
	if err != nil {
		return nil, fmt.Errorf("the schema %s: %w", schemaPath, err)
	}
	defer func() {
		if p := recover(); p != nil {
			se, ok := p.(*schemaError)
			if !ok {
				panic(p)
			}
			keys, err = nil, fmt.Errorf("%s: %w", schemaPath, se)
		}
	}()
	for _, key := range schema.keys {
		if ruleString(ruleTable(schema.get(key)), "type") == typ {
			keys = append(keys, key)
		}
	}
	return keys, nil
}

// The schema has a fault: Read returns it as an error.
type schemaError struct{ message string }

func (e *schemaError) Error() string { return "the schema: " + e.message }

// errDone stops the read after the errors that end it.
var errDone = errors.New("done")

type reader struct {
	schema  *table
	kind    string
	records []Record
	bad     bool
	lines   []string
	data    *table
	// starts and ends: the lines of each top-level key of a flat kind.
	starts map[string]int
	ends   map[string]int
	// statement caches startsStatement.
	statement map[int]bool
	// headers: the flat path of a table and a dot -> the line of its header.
	headers     map[string]int
	firstHeader int
}

func (r *reader) record(rtype, key string, line, end int, text string) {
	r.records = append(r.records, Record{Type: rtype, Key: key, Line: line, End: end, Text: text})
}

// error adds an error record. A message can quote a key or a value of the
// file: each terminal control character in it gets its visible form.
func (r *reader) error(code string, line int, message string) {
	r.bad = true
	r.record("error", code, line, line, shown(message))
}

// result gives the records: of a bad file, its errors only.
func (r *reader) result() []Record {
	if !r.bad {
		return r.records
	}
	return slices.DeleteFunc(r.records, func(x Record) bool { return x.Type != "error" })
}

// splitLines gives the lines as TOML counts them: split at "\n" only (a
// "\r" before it goes).
func splitLines(t string) []string {
	out := strings.Split(t, "\n")
	for i := range out {
		out[i] = strings.TrimSuffix(out[i], "\r")
	}
	if len(out) > 0 && out[len(out)-1] == "" {
		out = out[:len(out)-1]
	}
	return out
}

func (r *reader) read(raw []byte) (err error) {
	defer func() {
		if p := recover(); p != nil {
			se, ok := p.(*schemaError)
			if !ok {
				panic(p)
			}
			err = se
		}
	}()
	err = r.check(raw)
	if errors.Is(err, errDone) {
		return nil
	}
	return err
}

func (r *reader) check(raw []byte) error {
	if i := invalidUTF8(raw); i >= 0 {
		r.error("syntax", bytes.Count(raw[:i], []byte("\n"))+1, "not valid UTF-8")
		return errDone
	}
	text := string(raw)
	data, err := parse(raw)
	if err != nil {
		var se *syntaxError
		if !errors.As(err, &se) {
			return err
		}
		// At the end of the document, the parser can name the line after
		// the last newline: the line is then the last line of the file.
		last := max(len(splitLines(text)), 1)
		line := se.line
		if line < 1 || line > last {
			line = last
		}
		r.error("syntax", line, "not valid TOML: "+se.message)
		return errDone
	}
	r.data = data
	r.lines = splitLines(text)

	// A key with "newest" (the format of a manifest) is read first: a
	// newer file can have keys that this schema does not know.
	for _, key := range r.schema.keys {
		rules := ruleTable(r.schema.get(key))
		v := data.get(key)
		newest := rules.get("newest")
		if newest != nil && newest.kind == kindInt && v != nil && v.kind == kindInt && v.num > newest.num {
			line := r.keyLine(key, len(r.lines)+1)
			if line == 0 {
				line = 1
			}
			r.error("newer-format", line, fmt.Sprintf("'%s' is %d: this file needs a newer agentbox", key, v.num))
			return errDone
		}
	}

	// A line of a multi-line string can look like a key: refused first.
	// The lines up to the closing quotes are skipped.
	closing := ""
	for n, s := range r.lines {
		if closing != "" {
			if strings.Contains(s, closing) {
				closing = ""
			}
			continue
		}
		closing = opensMultiLine(s)
		if closing != "" {
			r.error("multi-line-string", n+1, "a multi-line string is not allowed")
			if strings.Contains(s[strings.Index(s, closing)+3:], closing) {
				closing = ""
			}
		}
	}
	if r.bad {
		return errDone
	}

	// The line of each key: a scan for a bare key at the start of a line,
	// checked against the keys of the file. A line in a multi-line inline
	// table does not start a statement, and does not count. A value ends
	// before the next key, without the empty lines and comments in between.
	r.starts = map[string]int{}
	for n, s := range r.lines {
		m := keyLineRE.FindStringSubmatch(s)
		if m == nil || data.get(m[1]) == nil {
			continue
		}
		if _, ok := r.starts[m[1]]; !ok && r.startsStatement(n+1) {
			r.starts[m[1]] = n + 1
		}
	}
	r.ends = map[string]int{}
	for key, start := range r.starts {
		end := len(r.lines) + 1
		for _, s := range r.starts {
			if s > start && s < end {
				end = s
			}
		}
		end--
		for end > start && (pyStrip(r.lines[end-1]) == "" || strings.HasPrefix(pyStrip(r.lines[end-1]), "#")) {
			end--
		}
		r.ends[key] = end
	}

	if r.kind == "manifest" {
		r.manifest()
		return nil
	}
	r.flat()
	return nil
}

// invalidUTF8 gives the offset of the first byte that is not valid UTF-8,
// else -1.
func invalidUTF8(b []byte) int {
	for i := 0; i < len(b); {
		c, size := utf8.DecodeRune(b[i:])
		if c == utf8.RuneError && size == 1 {
			return i
		}
		i += size
	}
	return -1
}

// pySpace is the class of the white space of Python (str.isspace, and \s
// in a pattern of a str): more than \s of Go.
const pySpace = `[\s\x0b\x1c-\x1f\x{85}\x{a0}\x{1680}\x{2000}-\x{200a}\x{2028}\x{2029}\x{202f}\x{205f}\x{3000}]`

func isPySpace(r rune) bool {
	switch r {
	case ' ', '\t', '\n', '\v', '\f', '\r', 0x1c, 0x1d, 0x1e, 0x1f, 0x85, 0xa0, 0x1680,
		0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
		return true
	}
	return r >= 0x2000 && r <= 0x200a
}

func pyStrip(s string) string  { return strings.TrimFunc(s, isPySpace) }
func pyLStrip(s string) string { return strings.TrimLeftFunc(s, isPySpace) }

// pyMatch compiles a pattern of the Python reader for a match at the start
// of the line (re.match). Write \s of Python as ws.
func pyMatch(pattern string) *regexp.Regexp {
	return regexp.MustCompile(`^` + pattern)
}

const ws = pySpace

var keyLineRE = pyMatch(ws + `*([A-Za-z0-9_-]+)` + ws + `*=`)

// findLine gives the first line that matches pattern and starts a
// statement, else def.
func (r *reader) findLine(pattern string, def int) int {
	re := pyMatch(pattern)
	for n, s := range r.lines {
		if re.MatchString(s) && r.startsStatement(n+1) {
			return n + 1
		}
	}
	return def
}

// startsStatement is true when line n starts a key or a header. The text
// before such a line is complete TOML; a line in a multi-line array is not.
func (r *reader) startsStatement(n int) bool {
	ok, seen := r.statement[n]
	if !seen {
		ok = validate([]byte(strings.Join(r.lines[:n-1], "\n"))) == nil
		r.statement[n] = ok
	}
	return ok
}

// keyLine gives the line of a top-level key (key =, "key" =, key.x =)
// before line 'before', else 0.
func (r *reader) keyLine(key string, before int) int {
	k := regexp.QuoteMeta(key)
	re := pyMatch(ws + `*(?:` + k + `|"` + k + `"|'` + k + `')` + ws + `*[.=]`)
	for n := 1; n < before && n <= len(r.lines); n++ {
		if re.MatchString(r.lines[n-1]) && r.startsStatement(n) {
			return n
		}
	}
	return 0
}

// opensMultiLine gives the quotes that open a multi-line string on line s,
// else "". Single-line strings and the comment are skipped, so a """
// inside them does not count.
func opensMultiLine(line string) string {
	s := []rune(line)
	has := func(i int, q string) bool { return strings.HasPrefix(string(s[i:]), q) }
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '#' {
			return ""
		}
		if has(i, `"""`) || has(i, `'''`) {
			return string(s[i : i+3])
		}
		if c == '"' {
			i++
			for i < len(s) && s[i] != '"' {
				if s[i] == '\\' {
					i += 2
				} else {
					i++
				}
			}
		} else if c == '\'' {
			j := slices.Index(s[i+1:], '\'')
			if j < 0 {
				return ""
			}
			i += 1 + j
		}
	}
	return ""
}

// ruleTable gives the table of a rule of the schema.
func ruleTable(v *value) *table {
	if v == nil || v.kind != kindTable {
		panic(&schemaError{"a rule is not a table"})
	}
	return v.table
}

func ruleString(rules *table, key string) string {
	v := rules.get(key)
	if v == nil || v.kind != kindString {
		panic(&schemaError{fmt.Sprintf("'%s' is not a string", key)})
	}
	return v.str
}

// ruleFlag is true when the rule has key = true.
func ruleFlag(rules *table, key string) bool {
	v := rules.get(key)
	return v != nil && v.kind == kindBool && v.flag
}

// fullMatch is re.fullmatch of Python for a pattern of the schema.
func fullMatch(pattern, s string) bool {
	re, err := regexp.Compile(`^(?:` + pattern + `)$`)
	if err != nil {
		panic(&schemaError{fmt.Sprintf("the pattern %s: %v", pattern, err)})
	}
	return re.MatchString(s)
}

// formError gives the code and message for a value in a form that is
// refused. newline: a newline in a string is allowed.
func formError(key string, v *value, newline bool) (string, string, bool) {
	switch v.kind {
	case kindFloat:
		return "float", fmt.Sprintf("'%s': a float is not allowed; use quotes", key), true
	case kindDate:
		return "date", fmt.Sprintf("'%s': a date or time is not allowed; use quotes", key), true
	case kindTable:
		return "table", fmt.Sprintf("'%s': a table is not allowed", key), true
	case kindString:
		if c, ok := firstControl(v.str, newline); ok {
			return "control-character", fmt.Sprintf("'%s': the control character %s in a value is not allowed", key, shown(string(c))), true
		}
	case kindList:
		for _, item := range v.list {
			if code, msg, ok := formError(key, item, false); ok {
				return code, msg, true
			}
		}
	}
	return "", "", false
}

// forBash gives the value as bash gets it, or a message for a wrong type.
func forBash(key string, v *value, want string) (string, string) {
	join := " "
	if want == "any" {
		switch v.kind {
		case kindBool:
			want = "bool"
		case kindInt:
			want = "int"
		case kindString:
			want = "string"
		case kindList:
			want = "list"
		}
		join = ","
	}
	switch {
	case want == "string" && v.kind == kindString:
		return v.str, ""
	case want == "int" && v.kind == kindInt:
		return strconv.FormatInt(v.num, 10), ""
	case want == "bool" && v.kind == kindBool:
		if v.flag {
			return "1", ""
		}
		return "0", ""
	case want == "list" && v.kind == kindList:
		items := make([]string, 0, len(v.list))
		for _, item := range v.list {
			var s string
			switch item.kind {
			case kindString:
				s = item.str
			case kindInt:
				s = strconv.FormatInt(item.num, 10)
			default:
				return "", fmt.Sprintf("'%s': an item of the list must be a string or an integer", key)
			}
			if s == "" {
				return "", fmt.Sprintf("'%s': an item of the list cannot be empty", key)
			}
			if strings.ContainsAny(s, " ,") {
				return "", fmt.Sprintf("'%s': an item of the list cannot hold a space or a comma", key)
			}
			items = append(items, s)
		}
		return strings.Join(items, join), ""
	}
	names := map[string]string{"string": "a string", "int": "an integer", "bool": "true or false", "list": "a list"}
	name, ok := names[want]
	if !ok {
		panic(&schemaError{fmt.Sprintf("'%s': no type '%s'", key, want)})
	}
	return "", fmt.Sprintf("'%s' must be %s", key, name)
}

// flat checks a file of a flat kind: top-level keys only.
func (r *reader) flat() {
	for _, key := range r.data.keys {
		v := r.data.get(key)
		line, hasLine := r.starts[key]
		if strings.Contains(key, ".") {
			def := line
			if !hasLine {
				def = 1
			}
			r.error("dot-in-key", r.findLine(ws+`*["'][^"']*\.`, def), "a key with a dot is not allowed")
			continue
		}
		header := r.findLine(ws+`*\[+`+ws+`*`+regexp.QuoteMeta(key)+ws+`*[\].]`, 0)
		if !hasLine && header != 0 {
			// A table header: [x], [x.y] or [[x]].
			r.error("table", header, fmt.Sprintf("'%s': a table is not allowed", key))
			continue
		}
		if !hasLine && v.kind == kindTable {
			// A dotted key: "a.b = 1" makes a table "a".
			r.error("dot-in-key", r.findLine(ws+`*`+regexp.QuoteMeta(key)+ws+`*\.`, 1), "a key with a dot is not allowed")
			continue
		}
		if !hasLine {
			r.error("quoted-key", r.findLine(ws+`*["']`+regexp.QuoteMeta(key)+`["']`+ws+`*=`, 1), "a key in quotes is not allowed")
			continue
		}
		if code, msg, ok := formError(key, v, false); ok {
			r.error(code, line, msg)
			continue
		}
		var converted, message string
		if rule := r.schema.get(key); rule != nil {
			converted, message = forBash(key, v, ruleString(ruleTable(rule), "type"))
		} else if r.kind == "config" {
			// A setting of a module has no type: each type is good, and an
			// array joins with a comma. The checks in module.toml validate
			// the value. internal/settings warns about a key
			// that no module has.
			converted, message = forBash(key, v, "any")
		} else {
			r.error("unknown-key", line, fmt.Sprintf("unknown key '%s'", key))
			continue
		}
		if message != "" {
			r.error("type", line, message)
			continue
		}
		r.record("value", key, line, r.ends[key], converted)
	}
	for _, key := range r.schema.keys {
		if ruleFlag(ruleTable(r.schema.get(key)), "required") && r.data.get(key) == nil {
			r.error("missing-key", 1, fmt.Sprintf("the key '%s' is missing", key))
		}
	}
}

// manifest checks a file of the kind manifest, with nested tables. The flat
// path of a value is its keys with a dot between them. An array of tables
// counts from 0 (servers.0.name). A table has the line of its header
// ([settings.X], [[servers]]), else the line of its key. A value in a
// table has the line of its table. An inline table in an array can be on
// any line of the array: it has line 0, and the message gives the path
// only.
func (r *reader) manifest() {
	r.headers = map[string]int{}
	arrays := map[string]int{} // the flat path of an array of tables -> its last index
	for n, s := range r.lines {
		if !strings.HasPrefix(pyLStrip(s), "[") || !r.startsStatement(n+1) {
			continue
		}
		t, err := parse([]byte(s))
		if err != nil {
			continue
		}
		path := ""
		node := &value{kind: kindTable, table: t}
		for node.kind == kindTable && len(node.table.keys) == 1 {
			key := node.table.keys[0]
			node = node.table.get(key)
			path += key
			if node.kind == kindList {
				if _, ok := arrays[path]; !ok {
					arrays[path] = -1
				}
				arrays[path]++
				node = node.list[0]
			}
			if i, ok := arrays[path]; ok {
				path += "." + strconv.Itoa(i)
			}
			path += "."
		}
		r.headers[path] = n + 1
	}
	r.firstHeader = len(r.lines) + 1
	for _, n := range r.headers {
		r.firstHeader = min(r.firstHeader, n)
	}
	r.walk(r.data, r.schema, "", 0)
}

// headerLine gives the first line of a header of path or of a table in it,
// else def.
func (r *reader) headerLine(path string, def int) int {
	line, found := 0, false
	for p, n := range r.headers {
		if strings.HasPrefix(p, path+".") && (!found || n < line) {
			line, found = n, true
		}
	}
	if !found {
		return def
	}
	return line
}

// walk checks a table of a manifest against its rules, and adds a record
// for each value. line: the line for a value in this table.
func (r *reader) walk(t *table, rules *table, prefix string, line int) {
	star := rules.get("*")
	for _, key := range t.keys {
		v := t.get(key)
		path := prefix + key
		ruleValue := rules.get(key)
		if ruleValue == nil {
			ruleValue = star
		}
		// As "rule is rules.get('*')" in Python: also for the key "*".
		fromStar := star != nil && ruleValue == star
		var rule *table
		want := ""
		if ruleValue != nil {
			rule = ruleTable(ruleValue)
			want = ruleString(rule, "type")
		}
		at := line
		if prefix == "" {
			at = r.keyLine(key, r.firstHeader)
		}
		if v.kind == kindTable || v.kind == kindList {
			at = r.headerLine(path, at)
		}
		switch {
		case strings.Contains(key, "."):
			r.error("dot-in-key", at, fmt.Sprintf("'%s': a key with a dot is not allowed", path))
		case rule == nil:
			r.error("unknown-key", at, fmt.Sprintf("unknown key '%s'", path))
		case fromStar && !fullMatch(ruleString(rule, "names"), key):
			r.error("bad-name", at, fmt.Sprintf("'%s': the name must match %s", path, ruleString(rule, "names")))
		case want == "table":
			if v.kind != kindTable {
				r.error("type", at, fmt.Sprintf("'%s' must be a table", path))
				continue
			}
			keys := ruleTable(rule.get("keys"))
			if keys.get("*") != nil {
				r.record("value", path, at, at, strings.Join(v.table.keys, " "))
			}
			r.walk(v.table, keys, path+".", at)
		case want == "array-of-tables":
			if v.kind != kindList || slices.ContainsFunc(v.list, func(x *value) bool { return x.kind != kindTable }) {
				r.error("type", at, fmt.Sprintf("'%s' must be an array of tables", path))
				continue
			}
			r.record("value", path+".#", at, at, strconv.Itoa(len(v.list)))
			keys := ruleTable(rule.get("keys"))
			for i, item := range v.list {
				p := path + "." + strconv.Itoa(i)
				r.walk(item.table, keys, p+".", r.headerLine(p, line))
			}
		case want == "strings":
			if code, msg, ok := formError(path, v, false); ok {
				r.error(code, at, msg)
				continue
			}
			if v.kind != kindList || slices.ContainsFunc(v.list, func(x *value) bool { return x.kind != kindString }) {
				r.error("type", at, fmt.Sprintf("'%s' must be a list of strings", path))
				continue
			}
			r.record("value", path+".#", at, at, strconv.Itoa(len(v.list)))
			for i, item := range v.list {
				r.record("value", path+"."+strconv.Itoa(i), at, at, item.str)
			}
		default:
			if code, msg, ok := formError(path, v, ruleFlag(rule, "newline")); ok {
				r.error(code, at, msg)
				continue
			}
			converted, message := forBash(path, v, want)
			if message != "" {
				r.error("type", at, message)
				continue
			}
			if rule.get("items") != nil && ruleString(rule, "items") != "" {
				pattern := ruleString(rule, "items")
				if slices.ContainsFunc(v.list, func(x *value) bool { return !fullMatch(pattern, itemString(x)) }) {
					r.error("bad-name", at, fmt.Sprintf("'%s': each item must match %s", path, pattern))
					continue
				}
			}
			r.record("value", path, at, at, converted)
		}
	}
	for _, key := range rules.keys {
		if ruleFlag(ruleTable(rules.get(key)), "required") && t.get(key) == nil {
			at := 1
			if prefix != "" {
				at = line
			}
			r.error("missing-key", at, fmt.Sprintf("the key '%s' is missing", prefix+key))
		}
	}
}

// itemString is str() of Python for an item of a list: a string or an
// integer (forBash checked that).
func itemString(v *value) string {
	if v.kind == kindInt {
		return strconv.FormatInt(v.num, 10)
	}
	return v.str
}
