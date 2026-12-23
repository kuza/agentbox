package manifest

import (
	"context"
	"fmt"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// The built-in Checks of a Setting (check = "<name>"). A
// Check gives the fields of the value, or the reason why the value fails.

// shortcut: no IPv6 address and no IDN host in a URL, add them when a module needs one.
var urlRE = regexp.MustCompile(`^(https?)://([A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*)(:([1-9][0-9]{0,4}))?(/[A-Za-z0-9._~:/%+=,!*-]*)?$`)

func checkURL(v string, base bool) (map[string]string, string) {
	m := urlRE.FindStringSubmatch(v)
	if m != nil && m[4] != "" {
		if p, _ := strconv.Atoi(m[4]); p > 65535 {
			m = nil
		}
	}
	if m == nil {
		why := "not an http:// or https:// URL: a host, an optional port from 1 to 65535 and an optional path, with no user@, query or fragment"
		// A URL from the browser often has a query, such as ?orgId=1:
		// name the part to remove.
		if i := strings.IndexAny(v, "?#"); i >= 0 {
			part := shownText(v[i:])
			why += "; remove the part from \"" + part[:1] + "\": \"" + part + "\""
		}
		return nil, why
	}
	path := m[5]
	if base && path != "" && path != "/" {
		return nil, "not an http:// or https:// URL with no path"
	}
	f := map[string]string{"scheme": m[1], "host": m[2], "port": m[4], "hostport": m[2] + m[3]}
	f["base"] = f["scheme"] + "://" + f["hostport"] + strings.TrimRight(path, "/")
	return f, ""
}

var portRE = regexp.MustCompile(`^[1-9][0-9]{0,4}$`)

func checkPort(v string) string {
	if portRE.MatchString(v) {
		if p, _ := strconv.Atoi(v); p <= 65535 {
			return ""
		}
	}
	return "not a port: a number from 1 to 65535, with no 0 at the start"
}

var nameCheckRE = regexp.MustCompile(`^[A-Za-z0-9]+(-[A-Za-z0-9]+)*$`)

// checkName is the rule of a GitHub name.
func checkName(v string) string {
	if len(v) <= 39 && nameCheckRE.MatchString(v) {
		return ""
	}
	return "not a name: letters, digits and -, with no - at the start or the end, no --, and at most 39 characters"
}

// checkFile: a file that exists and that agentbox can read. A relative
// path is relative to w.Base.
func checkFile(ctx context.Context, h Host, w Where, v string) string {
	p := v
	if w.Base != "" && !filepath.IsAbs(p) {
		p = w.Base + "/" + p
	}
	if h != nil {
		if info, err := h.Stat(ctx, p); err == nil && info.Mode().IsRegular() && h.Readable(ctx, p) {
			return ""
		}
	}
	return "not a file that agentbox can read"
}

// checkCommand: the first word is a name that PATH has, or an absolute
// path of a program. It gives the absolute path of the program.
func checkCommand(ctx context.Context, h Host, w Where, v string) (path, why string) {
	if shown, _ := shownForm(v); shown != v {
		return "", "not a command: it has a control character"
	}
	words := commandWords(v)
	if len(words) == 0 {
		return "", "not a command: it has no word"
	}
	cmd := words[0]
	if strings.Contains(cmd, "/") && !filepath.IsAbs(cmd) {
		return "", "not a command: the first word must be a name or an absolute path"
	}
	if h != nil {
		if p, err := h.LookPath(ctx, w.Path, cmd); err == nil {
			return p, ""
		}
	}
	return "", "the command '" + shownText(cmd) + "' is not in PATH, or agentbox cannot run it"
}

// commandWords splits a command at runs of spaces. No shell runs.
func commandWords(v string) []string {
	return strings.FieldsFunc(v, func(c rune) bool { return c == ' ' })
}

// runChecks runs the Checks of the Setting k on one value, in this order:
// regex, check, range. code is the name of the Check that failed.
func (r *resolve) runChecks(ctx context.Context, k, short, v string) (code string, fields map[string]string, why string) {
	at := "settings." + short + "."
	if re := r.m.v[at+"regex"]; re != "" {
		if !fullRegex(re).MatchString(v) {
			return "regex", nil, "the value must match " + re
		}
	}
	switch c := r.m.v[at+"check"]; c {
	case "":
	case "command":
		p, why := checkCommand(ctx, r.host, r.where, v)
		if why != "" {
			return c, nil, why
		}
		r.command[k] = p
	default:
		w := r.where
		if r.m.format >= 2 && r.deflt[k] {
			// A relative path that the Manifest gives.
			if w.Base = w.Home; w.Base == "" && c == "file" && !filepath.IsAbs(v) {
				return c, nil, "agentbox does not know its home for this relative path"
			}
		}
		if fields, why = r.runCheck(ctx, c, w, v); why != "" {
			return c, nil, why
		}
	}
	if lim := words(r.m.v[at+"range"]); len(lim) == 2 {
		n, err := strconv.ParseInt(v, 10, 64)
		lo, _ := strconv.ParseInt(lim[0], 10, 64)
		hi, _ := strconv.ParseInt(lim[1], 10, 64)
		if err != nil || strconv.FormatInt(n, 10) != v || n < lo || n > hi {
			return "range", nil, "not a number from " + lim[0] + " to " + lim[1]
		}
	}
	return "", fields, ""
}

// fullRegex compiles the pattern of the Check regex: the full value must
// match. Load refused a pattern that does not compile.
func fullRegex(pattern string) *regexp.Regexp {
	return regexp.MustCompile(`\A(?:` + pattern + `)\z`)
}

// runCheck runs the Check c on one value. It gives the fields (url and
// url-base only) and the reason of a failure.
func (r *resolve) runCheck(ctx context.Context, c string, w Where, v string) (map[string]string, string) {
	switch c {
	case "url":
		return checkURL(v, false)
	case "url-base":
		return checkURL(v, true)
	case "port":
		return nil, checkPort(v)
	case "name":
		return nil, checkName(v)
	case "file":
		return nil, checkFile(ctx, r.host, w, v)
	}
	// Load refused each other Check (unknown-check).
	return nil, fmt.Sprintf("'%s' is not a check", c)
}
