package toml

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"regexp"
	"strings"
	"syscall"
	"unicode/utf8"
)

// ConvertOld is the writer of the conversion: an old file of agentbox
// v0.1.x as TOML. A start uses it (internal/oldfiles), and also agentbox
// uninstall (internal/uninstall). The forms of the old file:
//
//	hosts  one host per line, # starts a comment (an egress group)
//	keys   KEY=VALUE lines, as load_config of v0.1.x read them (the
//	       settings). A key outside the schema is a setting of a module:
//	       a string. An empty value of an int or bool, or a value with a
//	       terminal control character, becomes a comment, with a warning.
//	source the same parser, but the last of two equal keys wins, as in
//	       source_value (lib/skills.sh). The parser of load_config
//	       (v0.1.x) also removes quotes, "export " and a " # note", which
//	       source_value did not: such a source gets the value that you
//	       meant.
//
// Each value gets the type of its key in the schema, not the type that
// its look suggests. A key that the schema does not know becomes a
// comment. The comments of the old file stay.
//
// The rules and the output are those of lib/toml-writer.py of agentbox
// v0.5.0. The text rules are also those of Python: its white space, and
// one U+FFFD for each bad part of a byte sequence that is not UTF-8.
//
// The error is for a failure of the writer: a schema that it cannot read,
// or an unknown form.
func ConvertOld(schemaPath, form, path string) (*Conversion, error) {
	if form != "hosts" && form != "keys" && form != "source" {
		return nil, fmt.Errorf("unknown form '%s'; the forms are hosts, keys and source", form)
	}
	raw, err := os.ReadFile(schemaPath)
	if err != nil {
		return nil, err
	}
	schema, err := parse(raw)
	if err != nil {
		return nil, fmt.Errorf("the schema %s: %w", schemaPath, err)
	}
	c := &converter{schema: schema, form: form, path: path}
	data, err := os.ReadFile(path)
	if err != nil {
		c.message(1, "cannot read the file: "+strerror(err))
		return &Conversion{Messages: c.messages, Failed: true}, nil
	}
	// Bash splits lines at "\n" only. Bytes that are not UTF-8 become
	// U+FFFD: allowed in a comment, refused in a value.
	c.old = strings.Split(decodeReplace(data), "\n")
	for i := range c.old {
		c.old[i] = strings.TrimSuffix(c.old[i], "\r")
	}
	if c.old[len(c.old)-1] == "" {
		c.old = c.old[:len(c.old)-1]
	}
	if form == "hosts" {
		c.hosts()
	} else {
		c.keys()
	}
	failed := false
	for _, e := range c.errors {
		if !e.dropped {
			c.message(e.line, e.text)
			failed = true
		}
	}
	if failed {
		return &Conversion{Messages: c.messages, Failed: true}, nil
	}
	return &Conversion{Out: []byte(strings.Join(c.out, "\n") + "\n"), Messages: c.messages}, nil
}

// Conversion is the result of ConvertOld.
//
//   - Out: the TOML file. Empty when Failed.
//   - Messages: "<old file>:<line>: <message>" lines, in their order. The
//     warnings come first, then the errors.
//   - Failed: the old file has errors, and Out is empty.
type Conversion struct {
	Out      []byte
	Messages []string
	Failed   bool
}

type converter struct {
	schema   *table
	form     string
	path     string
	old      []string
	out      []string
	messages []string
	errors   []convError
}

// convError is an error of the old file. A value of a source that v0.1.x
// did not use drops its errors.
type convError struct {
	line    int
	text    string
	dropped bool
}

// seenKey is a key of the old file that has its line in out.
type seenKey struct {
	index int    // the index of its line in out
	line  int    // its line in the old file
	text  string // the line, without spaces and "export "
	from  int    // its errors: errors[from:to]
	to    int
}

// message adds a message. A value in the text gets the visible form of
// its terminal control characters.
func (c *converter) message(line int, text string) {
	c.messages = append(c.messages, fmt.Sprintf("%s:%d: %s", c.path, line, shown(text)))
}

func (c *converter) error(line int, text string) {
	c.errors = append(c.errors, convError{line: line, text: text})
}

// rules gives the table of a key in the schema, or nil.
func (c *converter) rules(key string) *table {
	if v := c.schema.get(key); v != nil && v.kind == kindTable {
		return v.table
	}
	return nil
}

// typeOf gives the type of a key in the schema. ok is false for a key
// that the schema does not know.
func (c *converter) typeOf(key string) (string, bool) {
	t := c.rules(key)
	if t == nil {
		return "", false
	}
	if v := t.get("type"); v != nil && v.kind == kindString {
		return v.str, true
	}
	return "", true
}

// commentText gives text as TOML allows it in a comment: no control
// character other than a tab.
func commentText(text string) string {
	return strings.Map(func(r rune) rune {
		if (r < 32 && r != '\t') || r == 127 {
			return '?'
		}
		return r
	}, text)
}

// basicString gives value as a TOML basic string. A terminal control
// character is an error, as in the reader.
func (c *converter) basicString(line int, value string) string {
	if r, ok := firstControl(value, false); ok {
		c.error(line, fmt.Sprintf("the control character %s in a value is not allowed", shown(string(r))))
	}
	if strings.ContainsRune(value, utf8.RuneError) {
		c.error(line, "not valid UTF-8")
	}
	return configString(value)
}

// item gives an item of a list, with the rules of the reader.
func (c *converter) item(line int, value string) string {
	if strings.Contains(value, ",") {
		c.error(line, fmt.Sprintf("'%s': an item of a list cannot hold a comma", value))
	}
	return c.basicString(line, value)
}

var digits = regexp.MustCompile(`^[0-9]+$`)

// typed gives the value in TOML, by the type of the key in the schema.
func (c *converter) typed(line int, key, value string) string {
	want, ok := c.typeOf(key)
	if !ok {
		want = "string"
	}
	switch {
	case want == "list":
		var items []string
		for _, v := range strings.FieldsFunc(value, func(r rune) bool { return isPySpace(r) || r == ',' }) {
			items = append(items, c.item(line, v))
		}
		return "[" + strings.Join(items, ", ") + "]"
	case want == "bool" && (value == "0" || value == "1"):
		if value == "1" {
			return "true"
		}
		return "false"
	case want == "int" && digits.MatchString(value):
		// Bash arithmetic read "010" as octal 8; this writes 10. No
		// setting of v0.1.x uses such a value.
		if n := strings.TrimLeft(value, "0"); n != "" {
			return n
		}
		return "0"
	case want == "string":
		return c.basicString(line, value)
	}
	what := "a number"
	if want == "bool" {
		what = "0 or 1"
	}
	c.error(line, fmt.Sprintf("'%s' must be %s, not '%s'", key, what, value))
	return `""`
}

func (c *converter) hosts() {
	var items []string
	started := false // a host came: the lines go into the array
	for i, line := range c.old {
		n := i + 1
		host, rest, sharp := strings.Cut(line, "#")
		words := strings.FieldsFunc(host, isPySpace)
		if len(words) == 0 {
			switch s := pyStrip(line); {
			case !started:
				c.out = append(c.out, commentText(pyRstrip(line)))
			case s != "":
				items = append(items, "  "+commentText(s))
			default:
				items = append(items, "")
			}
			continue
		}
		if len(words) > 1 {
			c.error(n, "one host per line")
			continue
		}
		started = true
		text := "  " + c.item(n, words[0]) + ","
		if sharp {
			text += "  #" + commentText(rest)
		}
		items = append(items, text)
	}
	c.out = append(c.out, "hosts = [")
	c.out = append(c.out, items...)
	c.out = append(c.out, "]")
}

// The regular expressions of the keys forms, with the white space of
// Python (pySpace).
var (
	keyName   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
	quoted    = regexp.MustCompile(`^(?:"([^"]*)"(` + pySpace + `+#.*)?|'([^']*)'(` + pySpace + `+#.*)?)$`)
	noteStart = regexp.MustCompile(pySpace + `#`)
)

func (c *converter) keys() {
	seen := map[string]*seenKey{}
	for i, line := range c.old {
		n := i + 1
		s := pyStrip(line)
		if s == "" || strings.HasPrefix(s, "#") {
			c.out = append(c.out, commentText(pyRstrip(line)))
			continue
		}
		s = strings.TrimPrefix(s, "export ")
		key, value, eq := strings.Cut(s, "=")
		if !eq || !keyName.MatchString(key) {
			// load_config of v0.1.x ignored the line, with a warning.
			c.message(n, "not KEY=VALUE, kept as a comment")
			c.out = append(c.out, "# "+commentText(s))
			continue
		}
		note := ""
		if m := quoted.FindStringSubmatchIndex(value); m != nil {
			if m[2] >= 0 {
				value, note = value[m[2]:m[3]], group(value, m, 2)
			} else {
				value, note = value[m[6]:m[7]], group(value, m, 4)
			}
		} else if m := noteStart.FindStringIndex(value); m != nil {
			note = value[m[0]:]
			value = pyRstrip(value[:m[0]])
		} else {
			value = pyRstrip(value)
		}
		// The key of a setting in the same case, also a key of a module;
		// an old key of a description in uppercase becomes lowercase.
		name, known := key, true
		if c.form == "source" {
			if c.rules(key) == nil {
				name = strings.ToLower(key)
				known = isUpper(key) && c.rules(name) != nil
			}
		}
		if _, dup := seen[name]; c.form == "keys" && !dup {
			if why := c.keptWhy(key, value); why != "" {
				c.message(n, fmt.Sprintf("%s of '%s', kept as a comment", why, key))
				c.out = append(c.out, "# "+commentText(s))
				seen[name] = &seenKey{index: len(c.out) - 1, line: n, text: s, from: len(c.errors), to: len(c.errors)}
				continue
			}
		}
		if first, dup := seen[name]; known && dup && c.form == "source" {
			// source_value takes the last of two equal keys.
			c.message(first.line, fmt.Sprintf("'%s' again on line %d, kept as a comment", key, n))
			c.out[first.index] = "# " + commentText(first.text)
			// The value that v0.1.x did not use cannot stop the conversion.
			for j := first.from; j < first.to; j++ {
				c.errors[j].dropped = true
			}
		} else if _, dup := seen[name]; !known || dup {
			// load_config of v0.1.x took the first of two equal keys.
			why := "second time"
			if !known {
				why = "unknown key"
			}
			c.message(n, fmt.Sprintf("%s '%s', kept as a comment", why, key))
			c.out = append(c.out, "# "+commentText(s))
			continue
		}
		from := len(c.errors)
		text := name + " = " + c.typed(n, name, value)
		if note != "" {
			text += "  " + commentText(pyStrip(note))
		}
		c.out = append(c.out, text)
		seen[name] = &seenKey{index: len(c.out) - 1, line: n, text: s, from: from, to: len(c.errors)}
	}
	for _, name := range c.schema.keys {
		r := c.rules(name)
		if r == nil {
			continue
		}
		if req := r.get("required"); req == nil || req.kind != kindBool || !req.flag {
			continue
		}
		if _, ok := seen[name]; !ok {
			shownName := name
			if c.form == "source" {
				shownName = strings.ToUpper(name)
			}
			c.error(1, fmt.Sprintf("the key '%s' is missing", shownName))
		}
	}
}

// keptWhy says why a value of a setting stays as a comment, or gives "".
// v0.1.x took an empty value as not set, and a value of the wrong type
// gave a warning at most. The reader refuses a terminal control
// character, which v0.1.x kept (a tab, or a U+200E from a copy of a web
// page). None of these stops the conversion.
func (c *converter) keptWhy(key, value string) string {
	want, _ := c.typeOf(key)
	switch {
	case value == "" && (want == "bool" || want == "int"):
		return "empty value"
	case want == "bool" && value != "0" && value != "1":
		return "a value that is not 0 or 1"
	case want == "int" && !digits.MatchString(value):
		return "a value that is not a number"
	}
	if r, ok := firstControl(value, false); ok {
		return fmt.Sprintf("the control character %s in the value", shown(string(r)))
	}
	return ""
}

// group gives the text of group g of a match, or "" when it did not take
// part.
func group(s string, m []int, g int) string {
	if m[2*g] < 0 {
		return ""
	}
	return s[m[2*g]:m[2*g+1]]
}

// isUpper is str.isupper of Python for an ASCII key: one upper case
// letter or more, and no lower case letter.
func isUpper(s string) bool {
	return strings.ToLower(s) != s && strings.ToUpper(s) == s
}

func pyRstrip(s string) string { return strings.TrimRightFunc(s, isPySpace) }

// decodeReplace decodes UTF-8 as Python does with errors="replace": each
// maximal part of a bad sequence becomes one U+FFFD. Thus "\xe2\x80"
// gives one U+FFFD, and "\xed\xa0\x80" (a surrogate) gives three.
func decodeReplace(b []byte) string {
	var sb strings.Builder
	for len(b) > 0 {
		r, size := utf8.DecodeRune(b)
		if r == utf8.RuneError && size <= 1 {
			size = badPart(b)
		}
		sb.WriteRune(r)
		b = b[size:]
	}
	return sb.String()
}

// badPart gives the length of the bad part at the start of b: a lead byte
// and the continuation bytes that can follow it, up to the first byte
// that cannot.
func badPart(b []byte) int {
	var need int
	lo, hi := byte(0x80), byte(0xbf) // the range of the first continuation byte
	switch c := b[0]; {
	case c >= 0xc2 && c <= 0xdf:
		need = 1
	case c == 0xe0:
		need, lo = 2, 0xa0
	case c == 0xed:
		need, hi = 2, 0x9f
	case c >= 0xe1 && c <= 0xef:
		need = 2
	case c == 0xf0:
		need, lo = 3, 0x90
	case c == 0xf4:
		need, hi = 3, 0x8f
	case c >= 0xf1 && c <= 0xf3:
		need = 3
	default:
		return 1
	}
	n := 1
	for ; n <= need && n < len(b); n++ {
		if b[n] < lo || b[n] > hi {
			break
		}
		lo, hi = 0x80, 0xbf
	}
	return n
}

// strerror gives the reason of a failed read as Python gives it: the
// text of the C library, such as "No such file or directory".
func strerror(err error) string {
	var errno syscall.Errno
	if errors.As(err, &errno) {
		s := errno.Error()
		return strings.ToUpper(s[:1]) + s[1:]
	}
	var pe *fs.PathError
	if errors.As(err, &pe) {
		return pe.Err.Error()
	}
	return err.Error()
}
