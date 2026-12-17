package manifest

import (
	"context"
	"fmt"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// The built-in Checks of a Setting (mcp_valid_<check>, lib/mcp.sh). A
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

// runCheck runs the Check c on one value. It gives the fields (url and
// url-base only) and the reason of a failure.
func (r *resolve) runCheck(ctx context.Context, c, v string) (map[string]string, string) {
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
		return nil, checkFile(ctx, r.host, r.where, v)
	}
	// Load refused each other Check (unknown-check).
	return nil, fmt.Sprintf("'%s' is not a check", c)
}
