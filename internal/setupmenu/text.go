package setupmenu

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/sources"
)

// listDir gives the names of the regular files <dir>/*<ext>, with no ext,
// as the glob of bash: no name that starts with a dot. A link to a regular
// file counts.
func listDir(dir, ext string) []string {
	list, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []string
	for _, e := range list {
		n := e.Name()
		if strings.HasPrefix(n, ".") || !strings.HasSuffix(n, ext) {
			continue
		}
		if sources.IsFile(filepath.Join(dir, n)) {
			out = append(out, strings.TrimSuffix(n, ext))
		}
	}
	return out
}

// describe gives the text of an entry: the hosts of an Egress group, or the
// URL of a skill Source or a pi extension Source. A bad file gives its
// first error in parentheses, and an old file that is not converted gives
// a note. The text has at most 60 characters, cut at a space. "(yours)"
// comes first for a file of yours.
func (m *Model) describe(kind, name string) string {
	schema, key := "egress-group", "hosts"
	switch kind {
	case KindSkill:
		schema, key = "skill-source", "url"
	case KindPiExt:
		schema, key = "pi-extension-source", "url"
	}
	path, _ := m.finder.Find(name, m.dirs(kind)...)
	var text string
	if strings.HasSuffix(path, ".conf") {
		text = "(not converted, see the warning above)"
	} else {
		var errs bytes.Buffer
		if f, ok := sources.Read(m.places.SchemaDir, schema, path, &errs); ok {
			text = f.Values[key]
		} else {
			first, _, _ := strings.Cut(errs.String(), "\n")
			text = "(" + strings.TrimPrefix(first, dirOf(path)+"/") + ")"
		}
	}
	shown, cut := manifest.Shown(text, 60)
	if cut {
		if i := strings.LastIndex(shown, " "); i >= 0 {
			shown = shown[:i]
		}
		shown += " ..."
	}
	if strings.HasPrefix(path, m.places.Home+"/") {
		shown = "(yours) " + shown
	}
	return shown
}

// dirOf gives the text of path up to its last "/", as ${path%/*} of bash.
func dirOf(path string) string {
	if i := strings.LastIndex(path, "/"); i >= 0 {
		return path[:i]
	}
	return path
}

// trimSpace removes the spaces at the start and at the end of s, as the
// class [:space:] of bash does: the ASCII spaces, and in a UTF-8 locale
// also the other spaces of the C library (iswspace of glibc).
func trimSpace(s string) string {
	u := utf8Locale()
	space := func(r rune, size int) bool {
		switch {
		case r == ' ', r >= '\t' && r <= '\r':
			return true
		case !u, r == utf8.RuneError && size == 1:
			return false
		}
		return r == 0x1680 || (r >= 0x2000 && r <= 0x2006) || (r >= 0x2008 && r <= 0x200a) ||
			r == 0x2028 || r == 0x2029 || r == 0x205f || r == 0x3000
	}
	for s != "" {
		r, size := utf8.DecodeRuneInString(s)
		if !space(r, size) {
			break
		}
		s = s[size:]
	}
	for s != "" {
		r, size := utf8.DecodeLastRuneInString(s)
		if !space(r, size) {
			break
		}
		s = s[:len(s)-size]
	}
	return s
}

// utf8Locale is true when the character type of the locale is UTF-8: the
// first of LC_ALL, LC_CTYPE and LANG that has a value names it.
func utf8Locale() bool {
	for _, k := range []string{"LC_ALL", "LC_CTYPE", "LANG"} {
		if v := os.Getenv(k); v != "" {
			v = strings.ToLower(v)
			return strings.Contains(v, "utf-8") || strings.Contains(v, "utf8")
		}
	}
	return false
}
