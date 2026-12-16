package release

import (
	"slices"
	"strings"
)

// Notes gives the section of version v in a CHANGELOG.md: the first
// heading "## <v>" and its lines up to the next "## " heading. The second
// field of the heading is the version, thus text after it (a date) is
// allowed. A carriage return at the end of a line goes. Each line of the
// result ends with a newline.
func Notes(changelog, v string) string {
	var b strings.Builder
	on := false
	for _, line := range lines(changelog) {
		line = strings.TrimSuffix(line, "\r")
		if strings.HasPrefix(line, "## ") {
			if on {
				break
			}
			on = field2(line) == v
		}
		if on {
			b.WriteString(line + "\n")
		}
	}
	return b.String()
}

// NotesSince gives the sections of the releases after current up to new,
// newest first, each one time: what an update brings, also from the
// releases that it skips. With no section in that range, it gives the
// section of new.
func NotesSince(changelog, current, new string) string {
	var versions []string
	for _, line := range lines(changelog) {
		if !strings.HasPrefix(line, "## ") {
			continue
		}
		v := strings.TrimSuffix(field2(line), "\r")
		if versionRE.MatchString(v) && !slices.Contains(versions, v) {
			versions = append(versions, v)
		}
	}
	slices.SortFunc(versions, func(a, b string) int {
		switch {
		case Newer(a, b):
			return -1
		case Newer(b, a):
			return 1
		}
		return strings.Compare(b, a)
	})
	var b strings.Builder
	for _, v := range versions {
		if Newer(v, current) && !Newer(v, new) {
			b.WriteString(Notes(changelog, v))
		}
	}
	if b.Len() == 0 {
		return Notes(changelog, new)
	}
	return b.String()
}

// lines splits a text into lines, as awk reads records: a last line with
// no newline is a line too.
func lines(s string) []string {
	s = strings.TrimSuffix(s, "\n")
	if s == "" {
		return nil
	}
	return strings.Split(s, "\n")
}

// field2 gives the second field of a line, as awk splits it: blanks
// (spaces and tabs) separate the fields.
func field2(line string) string {
	f := strings.FieldsFunc(line, func(r rune) bool { return r == ' ' || r == '\t' })
	if len(f) < 2 {
		return ""
	}
	return f[1]
}
