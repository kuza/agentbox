package manifest

import (
	"fmt"
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/kuza/agentbox/internal/egress"
)

// token is a part of a template: literal text, or one of {{, }}, {...},
// { and }.
type token struct {
	text    string
	literal bool
}

// tokens splits a template as this regular expression does:
// ^([^{}]*)(\{\{|\}\}|\{[^{}]*\}|\{|\})(.*)$.
func tokens(t string) []token {
	var out []token
	for {
		i := strings.IndexAny(t, "{}")
		if i < 0 {
			if t != "" {
				out = append(out, token{text: t, literal: true})
			}
			return out
		}
		if i > 0 {
			out = append(out, token{text: t[:i], literal: true})
		}
		t = t[i:]
		n := 1
		switch {
		case strings.HasPrefix(t, "{{"), strings.HasPrefix(t, "}}"):
			n = 2
		case t[0] == '{':
			if j := strings.IndexAny(t[1:], "{}"); j >= 0 && t[1+j] == '}' {
				n = j + 2
			}
		}
		out = append(out, token{text: t[:n]})
		t = t[n:]
	}
}

// resolve holds the state of one resolution: the values of the Settings,
// and the Broken problems that it found. Load uses it with no values for
// step 5, and View with the values.
type resolve struct {
	m      *Module
	host   Host
	where  Where
	value  map[string]string   // the value of each Setting, by its full name
	field  map[string]string   // "<full name>.<field>" -> the field of its Check
	items  map[string][]string // the items of each list Setting
	failed map[string]bool     // the Settings that failed in step 6
	place  map[string]string   // the place of the value of each Setting
	deflt  map[string]bool     // the Settings with the value of the Manifest
	// command is the absolute path of the program of each Setting with the
	// Check command.
	command map[string]string
	derived map[string]substResult // the values of [values], by their names
	each    string                 // the list Setting of {item}
	probs   []Problem
}

func (m *Module) newResolve(host Host, w Where) *resolve {
	return &resolve{
		m: m, host: host, where: w,
		value:   map[string]string{},
		field:   map[string]string{},
		items:   map[string][]string{},
		failed:  map[string]bool{},
		place:   map[string]string{},
		deflt:   map[string]bool{},
		command: map[string]string{},
		derived: map[string]substResult{},
	}
}

// brokenAt adds a Broken problem at the line of the key path, and returns
// errStop.
func (r *resolve) brokenAt(code, path, text string) error {
	r.probs = append(r.probs, r.m.brokenProblem(code, path, r.m.lineOf(path), text))
	return errStop
}

// substResult is the result of a substitution.
type substResult struct {
	text string
	// unset has the full names of the Settings with no value that the
	// template uses, and of the Settings that failed in step 6. Such a
	// Setting gives empty text.
	unset []string
	// empty is "<full name>.<field>" for the first field of a Setting with
	// a value that gives empty text, else "".
	empty string
}

// subst expands the template t of the key path:
// {SETTING}, {SETTING.field}, {item} with item (only when hasItem), {module},
// {value} of [values] (only in the parts of format 2), and {{ and }}. A bad
// template or value is a Broken problem.
func (r *resolve) subst(path, t, item string, hasItem bool) (substResult, error) {
	var res substResult
	var b strings.Builder
	for _, tok := range tokens(t) {
		switch {
		case tok.literal:
			b.WriteString(tok.text)
			continue
		case tok.text == "{{":
			b.WriteString("{")
			continue
		case tok.text == "}}":
			b.WriteString("}")
			continue
		}
		name := strings.TrimSuffix(tok.text[1:], "}")
		key, fieldName, _ := strings.Cut(name, ".")
		fk := ""
		if key != "" {
			fk = r.m.full[key]
		}
		check := r.m.v["settings."+key+".check"]
		derived, isValue := r.derivedOf(path, name)
		val, why, code := "", "", "bad-substitution"
		switch {
		case len(tok.text) <= 2:
			why = fmt.Sprintf("'%s' is not a substitution: write {{ and }} for { and }", tok.text)
		case name == "item":
			if !hasItem {
				why = "{item} needs for_each in its table"
			}
			val = item
		case name == "module":
			val = r.m.name
		case key == "module":
			why = fmt.Sprintf("{%s}: {module} has no fields", name)
		case isValue:
			val = derived.text
			res.unset = append(res.unset, derived.unset...)
			if res.empty == "" {
				res.empty = derived.empty
			}
		case fk == "":
			why = fmt.Sprintf("{%s}: %s is not a setting of the manifest", name, key)
		case !r.m.checked(key):
			why = fmt.Sprintf("{%s}: the setting %s has no check", name, key)
			code = "unchecked-setting"
		case r.failed[fk]:
			res.unset = append(res.unset, fk)
		case name == key:
			val = r.value[fk]
		case r.m.list[fk] || !slices.Contains(checkFields[check], fieldName):
			why = fmt.Sprintf("{%s}: the check of %s gives no field %s", name, key, fieldName)
		default:
			val = r.field[fk+"."+fieldName]
			if val == "" && res.empty == "" && r.value[fk] != "" {
				res.empty = fk + "." + fieldName
			}
		}
		if why == "" {
			shown, notUTF8 := shownForm(val)
			if notUTF8 {
				why, code = fmt.Sprintf("{%s}: the value has bytes that are not UTF-8", name), "bad-value"
			} else if strings.ContainsAny(val, "| ") || shown != val {
				why, code = fmt.Sprintf("{%s}: the value has a |, a control character or a space", name), "bad-value"
			}
			from := fk
			if name == "item" {
				from = r.each
			}
			if why != "" && r.m.format >= 2 && r.place[from] != "" {
				// The line of the problem has the text, not the value.
				why += "; the value of " + from + " is from " + r.place[from]
			}
		}
		if why != "" {
			return res, r.brokenAt(code, path, path+": "+why)
		}
		if name != "item" && name != "module" && !isValue && r.value[fk] == "" {
			res.unset = append(res.unset, fk)
		}
		b.WriteString(val)
	}
	res.text = b.String()
	return res, nil
}

// itemsOf gives the items of the list Setting that the for_each at path
// names. The Setting needs list = true and a Check.
func (r *resolve) itemsOf(path string) ([]string, error) {
	key := r.m.v[path]
	fk := ""
	if key != "" {
		fk = r.m.full[key]
	}
	if fk == "" || !r.m.list[fk] {
		return nil, r.brokenAt("bad-substitution", path, fmt.Sprintf("%s: '%s' is not a setting with list = true", path, key))
	}
	if !r.m.checked(key) {
		return nil, r.brokenAt("unchecked-setting", path, fmt.Sprintf("%s: the setting %s has no check", path, key))
	}
	r.each = fk
	return r.items[fk], nil
}

// egressOK checks an egress host after the substitutions:
// bad-egress-host, then wide-egress-domain.
func (r *resolve) egressOK(host string) error {
	if !egress.HostOK(host) {
		return r.brokenAt("bad-egress-host", "egress",
			fmt.Sprintf("egress: '%s' is not a host name, .domain or host:port", host))
	}
	if name, _, _ := strings.Cut(host, ":"); r.m.gitRule && strings.HasPrefix(name, ".") && !strings.Contains(name[1:], ".") {
		return r.brokenAt("wide-egress-domain", "egress",
			fmt.Sprintf("egress: with git rules, '%s' allows too many hosts: use a .domain with two labels or more", host))
	}
	return nil
}

// shownForm gives the visible form of s by the rule of mcp_shown_into
// (lib/mcp.sh) and internal/toml/termtext.go. A terminal control character
// becomes \x1b (C0, DEL, C1) or <U+202E> (a bidirectional mark). A byte
// that is not part of valid UTF-8 becomes \x<2 hex digits> too, and
// notUTF8 is true.
func shownForm(s string) (shown string, notUTF8 bool) {
	shown, _, notUTF8 = shownCut(s, -1)
	return shown, notUTF8
}

// messageText gives a text of a Module or of a port for a message: a help, or
// the reason or the error of a port. A new line becomes a space, so that the
// text cannot look like a message of its own. Each other control character
// has its visible form.
func messageText(s string) string {
	shown, _ := shownForm(strings.ReplaceAll(s, "\n", " "))
	return shown
}

// shellWord gives s as one word of a shell command.
func shellWord(s string) string {
	if shellWordRE.MatchString(s) {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

var shellWordRE = regexp.MustCompile(`^[A-Za-z0-9_./:@%+=,-]+$`)

// shownText gives the visible form of s for a message (mcp_shown_text): at
// most 40 characters, then "...". A value can hold a token.
func shownText(s string) string {
	shown, cut, _ := shownCut(s, 40)
	if cut {
		shown += "..."
	}
	return shown
}

// Shown gives the visible form of s for a message (mcp_shown_into): at
// most max characters, or each character when max is -1. cut is true when
// it left out a part. The caller adds "..." after a cut.
func Shown(s string, max int) (shown string, cut bool) {
	shown, cut, _ = shownCut(s, max)
	return shown, cut
}

// ShownForm gives the visible form of s with each character, and notUTF8
// true when s has a byte that is not part of valid UTF-8 (shownForm).
// agentbox setup uses it for the check of a value (internal/setupmenu).
func ShownForm(s string) (shown string, notUTF8 bool) { return shownForm(s) }

// ShownText gives the visible form of s for a message (mcp_shown_text): at
// most 40 characters, then "...".
func ShownText(s string) string { return shownText(s) }

// shownCut gives the visible form of the first max characters of s (each
// character when max is -1), and cut true when it left out a part.
func shownCut(s string, max int) (shown string, cut, notUTF8 bool) {
	var b strings.Builder
	n := 0
	for i := 0; i < len(s); n++ {
		if n == max {
			return b.String(), true, notUTF8
		}
		r, size := utf8.DecodeRuneInString(s[i:])
		switch {
		case r == utf8.RuneError && size == 1:
			fmt.Fprintf(&b, "\\x%02x", s[i])
			notUTF8 = true
		case r < 0x20, r >= 0x7f && r <= 0x9f:
			fmt.Fprintf(&b, "\\x%02x", r)
		case r == 0x061c, r == 0x200e, r == 0x200f, r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069:
			fmt.Fprintf(&b, "<U+%04X>", r)
		default:
			b.WriteString(s[i : i+size])
		}
		i += size
	}
	return b.String(), false, notUTF8
}
