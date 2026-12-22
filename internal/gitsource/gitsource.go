// Package gitsource fetches the Modules from git and keeps their pending
// versions and skip records. It installs a version after the Consent, and
// runs the sync of a start (mcp_git_sync of lib/mcp-git.sh before ticket
// 20). The files on disk are the files of the bash code. Their format
// does not change:
//
//	mcp-modules.local.d/<name>.toml            the source file of a Module
//	mcp.git/<name>                             a relative link with the exact
//	                                           text ../mcp.git.d/versions/<name>.<tree>
//	mcp.git.d/versions/<name>.<tree>/          the files of an installed version
//	mcp.git.d/pending/<name>/                  the pending version
//	mcp.git.d/records/<name>.<tree>.install    URL, REF, SUBDIR, COMMIT, TREE
//	mcp.git.d/records/<name>.<tree>.consent    MODULE, URL, SUBDIR, TREE, COMMIT
//	mcp.git.d/records/<name>.pending           URL, REF, SUBDIR, COMMIT, TREE
//	mcp.git.d/records/<name>.skip              MODULE, URL, SUBDIR, TREE, COMMIT
//	mcp.git.d/tmp/                             the temporary directories
//	mcp.git.d/lock                             the write lock (flock, exclusive)
//	mcp.git.d/use.lock                         the use lock (package consent)
//	mcp.git.d/screen/<name>.lock               the screen lock (flock)
//
// The consent screen and the update screen are in screen.go. Until the
// runtime moves to Go, the sync runs lib/mcp-git-helper.sh to stop what a
// Module runs (module_remove).
package gitsource

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/sources"
	"github.com/kuza/agentbox/internal/toml"
)

// Sync holds the paths, the settings and the state of one sync.
type Sync struct {
	// Store gives the links, the records and the use lock.
	Store consent.Store
	// ScriptDir is the directory of the bash scripts of agentbox
	// (SCRIPT_DIR): the schemas, the shared Modules and the helper.
	ScriptDir string
	// Cache is the cache directory of agentbox:
	// ${XDG_CACHE_HOME:-$HOME/.cache}/agentbox.
	Cache string
	// Settings of agentbox, from the bash start.
	ABMCP        string // AB_MCP
	CheckUpdates string // AB_CHECK_UPDATES
	UpdateEvery  string // AB_UPDATE_EVERY
	Upgrade      string // AB_UPGRADE
	// Now is a manual run of check-updates.sh (MCP_GIT_NOW): the update
	// check runs each time.
	Now bool
	// Menu is an item of agentbox setup (MCP_GIT_MENU).
	Menu bool

	Stdout io.Writer
	Stderr io.Writer
	Warner sources.Warner

	// Removed gets the names that the removal removed with a warning
	// (MCP_GIT_REMOVED).
	Removed []string

	lock  *os.File // the write lock while the sync holds it
	asked bool     // MCP_GIT_ASKED
	sig   signals
}

// New gives a Sync for the agentbox home <home> and the scripts in
// <scriptDir>. The cache directory comes from XDG_CACHE_HOME and HOME.
func New(home, scriptDir string, stdout, stderr io.Writer) *Sync {
	cache := os.Getenv("XDG_CACHE_HOME")
	if cache == "" {
		cache = os.Getenv("HOME") + "/.cache"
	}
	return &Sync{
		Store:     consent.Store{Home: home},
		ScriptDir: scriptDir,
		Cache:     cache + "/agentbox",
		Stdout:    stdout,
		Stderr:    stderr,
		Warner:    sources.Warner{Stderr: stderr},
	}
}

func (s *Sync) home() string       { return s.Store.Home }
func (s *Sync) data() string       { return s.Store.DataDir() }
func (s *Sync) linkDir() string    { return s.Store.LinkDir() }
func (s *Sync) sourcesDir() string { return filepath.Join(s.home(), "mcp-modules.local.d") }
func (s *Sync) localDir() string   { return filepath.Join(s.home(), "mcp.local") }
func (s *Sync) schemaDir() string  { return filepath.Join(s.ScriptDir, "lib", "toml-schema") }

func (s *Sync) pendingDir(name string) string { return filepath.Join(s.data(), "pending", name) }
func (s *Sync) record(name, suffix string) string {
	return filepath.Join(s.data(), "records", name+"."+suffix)
}
func (s *Sync) versionDir(name, tree string) string {
	return filepath.Join(s.data(), "versions", name+"."+tree)
}

// say writes a message line of the sync to stderr.
func (s *Sync) say(format string, a ...any) {
	fmt.Fprintf(s.Stderr, "agentbox: "+format+"\n", a...)
}

// warn gives a warning of the start (ab_warn).
func (s *Sync) warn(format string, a ...any) { s.Warner.Warn(format, a...) }

// idRE matches a git object id (a tree or a commit): 40 hex digits,
// lowercase.
var idRE = regexp.MustCompile(`^[0-9a-f]{40}$`)

// treeOK is true for a git tree id.
func treeOK(t string) bool { return idRE.MatchString(t) }

// short gives the first 7 characters of a commit id.
func short(c string) string {
	if len(c) > 7 {
		return c[:7]
	}
	return c
}

// nameOK is the name rule of a Module from git (mcp_git_name_ok).
func nameOK(name string) bool {
	return sources.NameRE.MatchString(name) && !strings.Contains(name, "--") && !strings.HasSuffix(name, "-")
}

// shown gives the visible form of t with at most max characters, and
// "..." after a cut. max -1 cuts nothing.
func shown(t string, max int) string {
	v, cut := manifest.Shown(t, max)
	if cut {
		v += "..."
	}
	return v
}

// writeRecord writes the lines KEY=value of the pairs into file.
func writeRecord(file string, pairs ...string) error {
	var b strings.Builder
	for i := 0; i+1 < len(pairs); i += 2 {
		b.WriteString(pairs[i] + "=" + pairs[i+1] + "\n")
	}
	return os.WriteFile(file, []byte(b.String()), 0o666)
}

// lexists is true when path exists, also as a dangling link
// ([[ -e || -L ]] of bash).
func lexists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

// isLink is the test -L of bash.
func isLink(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.Mode()&os.ModeSymlink != 0
}

// glob gives the paths that match pattern, in the sort order of bytes. As
// in bash, a name that starts with "." matches only a pattern that starts
// with ".". Only the last element of pattern is a pattern. The directory
// part is a plain path, so "[", "*" and "?" in the home path match only
// themselves.
func glob(pattern string) []string {
	dir, base := filepath.Split(pattern)
	entries, err := os.ReadDir(filepath.Clean(dir))
	if err != nil {
		return nil
	}
	dot := strings.HasPrefix(base, ".")
	var out []string
	for _, e := range entries {
		n := e.Name()
		if strings.HasPrefix(n, ".") && !dot {
			continue
		}
		if ok, _ := filepath.Match(base, n); ok {
			out = append(out, dir+n)
		}
	}
	return out
}

// Source is the source of a Module: the values of its source file, or of
// an install record.
type Source struct {
	URL, Ref, Subdir string
}

// sourceRead reads the source file of the Module <name> and checks it
// (mcp_git_source_read). ok false: the source fails a rule. Then reason
// gives the reason, with the file and the line.
func (s *Sync) sourceRead(name string) (src Source, reason string, ok bool) {
	f := filepath.Join(s.sourcesDir(), name+".toml")
	if name == "git" {
		return Source{}, f + ": the name 'git' is not allowed for a module: rename the source file", false
	}
	if !nameOK(name) {
		return Source{}, fmt.Sprintf("%s: the name '%s' must have only a-z, 0-9 and single '-' characters, with no '-' at the end: rename the source file", f, name), false
	}
	if _, err := os.ReadFile(f); err != nil {
		return Source{}, "cannot read " + f, false
	}
	recs, err := toml.Read(filepath.Join(s.schemaDir(), "mcp-module-source.toml"), "mcp-module-source", f)
	if err != nil {
		return Source{}, f + ": the TOML reader failed", false
	}
	v := map[string]string{}
	l := map[string]int{}
	for _, r := range recs {
		switch r.Type {
		case "error":
			at := fmt.Sprintf("%s:%d", f, r.Line)
			if r.Line == 0 {
				at = f
			}
			return Source{}, fmt.Sprintf("%s: %s (%s)", at, r.Text, r.Key), false
		case "value":
			v[r.Key] = r.Text
			l[r.Key] = r.Line
		}
	}
	return valuesCheck(v["url"], v["ref"], v["subdir"],
		fmt.Sprintf("%s:%d: url", f, l["url"]), fmt.Sprintf("%s:%d: ref", f, l["ref"]), fmt.Sprintf("%s:%d: subdir", f, l["subdir"]))
}

var (
	urlUserRE   = `[A-Za-z0-9][A-Za-z0-9._~+-]*`
	urlHostRE   = `[A-Za-z0-9][A-Za-z0-9.-]*`
	urlRE       = regexp.MustCompile(`^(https|ssh)://(` + urlUserRE + `@)?` + urlHostRE + `(:[0-9]+)?(/.*)?$`)
	urlScpRE    = regexp.MustCompile(`^` + urlUserRE + `@` + urlHostRE + `:[^:].*$`)
	httpUserRE  = regexp.MustCompile(`^[Hh][Tt][Tt][Pp][Ss]?://[^/@]*@`)
	passwordRE  = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9+.-]*://[^/@]*:[^/@]*@`)
	passwordRE2 = regexp.MustCompile(`^[^/@:]*:[^/@]*@`)
)

// urlOK is true for a URL that agentbox accepts (mcp_git_url_ok).
func urlOK(u string) bool {
	if strings.ContainsAny(u, " \t\n\v\f\r") {
		return false
	}
	return urlRE.MatchString(u) || urlScpRE.MatchString(u)
}

// hasControl is true when t has a control character ([[:cntrl:]]).
func hasControl(t string) bool {
	for _, r := range t {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			return true
		}
	}
	return false
}

// valuesCheck checks the values of a source (mcp_git_values_check). The
// at* texts start the messages. The message does not show a user part or a
// password of the URL. After a failure, the Source keeps the URL and the
// ref, as in bash: the origin text shows them. A URL with a secret goes.
func valuesCheck(url, ref, subdir, atURL, atRef, atSubdir string) (Source, string, bool) {
	if httpUserRE.MatchString(url) {
		return Source{}, atURL + ": the URL has a user name, a password or a token before '@': agentbox does not keep secrets in a source file; remove the part before '@', and use a git credential helper", false
	}
	if passwordRE.MatchString(url) || passwordRE2.MatchString(url) {
		return Source{}, atURL + ": the URL has a password or a token (user:password@): agentbox does not keep secrets in a source file; use a git credential helper or an ssh key", false
	}
	if hasControl(url) || !urlOK(url) {
		return Source{URL: url, Ref: ref}, fmt.Sprintf("%s: '%s' is not a URL that agentbox accepts: use https://, ssh:// or user@host:path", atURL, url), false
	}
	if strings.HasPrefix(ref, "-") {
		return Source{URL: url, Ref: ref}, fmt.Sprintf("%s: '%s' must not start with '-'", atRef, ref), false
	}
	sub, err := sources.Subdir(subdir, atSubdir)
	if err != nil {
		return Source{URL: url, Ref: ref}, strings.TrimPrefix(err.Error(), "error: "), false
	}
	return Source{URL: url, Ref: ref, Subdir: sub}, "", true
}

// pairOK is true when the records of <tree> give a Consent
// (mcp_git_pair_ok).
func (s *Sync) pairOK(name, tree string) bool {
	_, ok := s.Store.Consent(name, tree)
	return ok
}

// linkTree reads the link mcp.git/<name> (mcp_git_link_tree). ok false:
// there is no link. tree is empty when the link does not have the exact
// form.
func (s *Sync) linkTree(name string) (tree string, ok bool) {
	link, ok := s.Store.Link(name)
	return link.Tree, ok
}

// hasPending is true when the Module has a pending version: the pending
// directory and its record (mcp_git_has_pending).
func (s *Sync) hasPending(name string) bool {
	return sources.IsDir(s.pendingDir(name)) && sources.IsFile(s.record(name, "pending"))
}

// hasData is true when agentbox has data of the Module on disk
// (mcp_git_has_data). Such data is the link, a record other than the skip
// record, or the pending directory.
func (s *Sync) hasData(name string) bool {
	if lexists(filepath.Join(s.linkDir(), name)) || sources.Exists(s.pendingDir(name)) {
		return true
	}
	for _, f := range glob(filepath.Join(s.data(), "records", name) + ".*") {
		if sources.Exists(f) && f != s.record(name, "skip") {
			return true
		}
	}
	return false
}

// State is the state of a name as a Module from git (mcp_git_state).
type State struct {
	// State is one of: bad source, name clash, not installed, not
	// allowed yet, no consent, installed, update waits, removed.
	State string
	// Clash is shared or yours when another Module has the name.
	Clash string
	// Reason is the reason of the state bad source.
	Reason string
	// Source has the values of the source file.
	Source
	HasLink bool
	// LinkDir is the version directory of the link.
	LinkDir string
	// LinkTree is the tree of the link.
	LinkTree string
	Consent  bool
	// Origin is the origin text (mcp_git_origin).
	Origin string
}

// state gives the state of <name>. ok false: <name> is not a Module from
// git: it has no source file and no data on disk.
func (s *Sync) state(name string) (st State, ok bool) {
	if link, has := s.Store.Link(name); has {
		st.HasLink = true
		st.LinkDir = link.Dir
		st.LinkTree = link.Tree
		st.Consent = link.Dir != "" && s.pairOK(name, link.Tree)
	}
	if !sources.IsFile(filepath.Join(s.sourcesDir(), name+".toml")) {
		if !s.hasData(name) {
			return State{}, false
		}
		st.State = "removed"
	}
	if sources.IsFile(filepath.Join(s.localDir(), name, "module.toml")) || sources.IsFile(filepath.Join(s.localDir(), name, "mcp.sh")) {
		st.Clash = "yours"
	} else if sources.IsFile(filepath.Join(s.ScriptDir, "mcp", name, "module.toml")) || sources.IsFile(filepath.Join(s.ScriptDir, "mcp", name, "mcp.sh")) {
		st.Clash = "shared"
	}
	if st.State == "removed" {
		st.Origin = s.origin(name, st.LinkDir, "")
		return st, true
	}
	src, reason, good := s.sourceRead(name)
	st.Source = src
	switch {
	case !good:
		st.State, st.Reason = "bad source", reason
	case st.Clash != "":
		st.State = "name clash"
	case st.Consent && s.hasPending(name):
		st.State = "update waits"
	case st.Consent:
		st.State = "installed"
	case st.HasLink:
		st.State = "no consent"
	case s.hasPending(name):
		st.State = "not allowed yet"
	default:
		st.State = "not installed"
	}
	st.Origin = s.origin(name, st.LinkDir, st.URL)
	return st, true
}

// origin gives the origin text of the Module (mcp_git_origin). It has the
// URL and the short commit from the install record of the installed
// version. With no such record, it has the URL of the source file.
func (s *Sync) origin(name, linkDir, srcURL string) string {
	url, commit := "", ""
	if linkDir != "" {
		tree := strings.TrimPrefix(filepath.Base(linkDir), name+".")
		if r, ok := consent.ReadRecord(s.record(name, tree+".install")); ok {
			url = r["URL"]
			if idRE.MatchString(r["COMMIT"]) {
				commit = short(r["COMMIT"])
			}
		}
	}
	if url == "" {
		url = srcURL
	}
	if url == "" {
		return ""
	}
	t := manifest.ShownText(url)
	if commit != "" {
		t += ", commit " + commit
	}
	return t
}

// sourceGone is true when the source file of the Module is surely gone
// (mcp_git_source_gone). Then the path does not exist in any form. Also,
// agentbox can read the directory of the source files, or it is missing.
func (s *Sync) sourceGone(name string) bool {
	dir := s.sourcesDir()
	if lexists(dir) {
		if !sources.IsDir(dir) || !accessible(dir) {
			return false
		}
	}
	return !lexists(filepath.Join(dir, name+".toml"))
}
