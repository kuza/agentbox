package gitsource

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/kuza/agentbox/internal/toml"
)

// The read side and the item "Add a module from git" for the menu of
// agentbox setup (internal/setupmenu). Before ticket 23, these were the
// bash functions mcp_git_state, mcp_git_skipped, mcp_git_source_gone,
// mcp_git_add_name_ok and mcp_git_add of lib/mcp-git.sh.

// State gives the state of <name> as a Module from git (mcp_git_state).
// ok false: <name> is not a Module from git. It has no source file and
// no data on disk.
func (s *Sync) State(name string) (State, bool) { return s.state(name) }

// Skipped is true when you skipped the pending version of <name>.
func (s *Sync) Skipped(name string) bool { return s.skipped(name) }

// SourceGone is true when the source file of <name> is surely gone. Then
// the next start removes the Module.
func (s *Sync) SourceGone(name string) bool { return s.sourceGone(name) }

// CheckValues checks the URL and the subdir that you type in the item
// "Add a module from git". The item has no ref. ok false: reason gives the
// reason. It starts with "url: " or "subdir: ", and does not show a user
// part or a password of the URL.
func CheckValues(url, subdir string) (reason string, ok bool) {
	_, reason, ok = valuesCheck(url, "", subdir, "url", "ref", "subdir")
	return reason, ok
}

// AddNameOK checks the name of a new Module from git
// (mcp_git_add_name_ok). ok false: reason gives the reason. These rules
// refuse a name:
//   - the name rule of a Module from git, and "git";
//   - a source file of that name;
//   - a shared Module (also context7) or a Module in mcp.local/;
//   - data of an earlier Module from git with that name. Its records
//     could install the earlier version again. The next start removes
//     the data. A skip record alone does not refuse the name: Add removes
//     it.
func (s *Sync) AddNameOK(name string) (reason string, ok bool) {
	src := filepath.Join(s.sourcesDir(), name+".toml")
	switch {
	case name == "git":
		return "the name 'git' is not allowed for a module", false
	case !nameOK(name):
		return fmt.Sprintf("the name '%s' must have only a-z, 0-9 and single '-' characters, with no '-' at the end", name), false
	case lexists(src):
		return "the source file " + src + " exists already", false
	case name == "context7" || lexists(filepath.Join(s.ScriptDir, "mcp", name)):
		return "'" + name + "' is the name of a shared module of agentbox", false
	case lexists(filepath.Join(s.localDir(), name)):
		return "'" + name + "' is the name of your module in " + s.localDir(), false
	}
	old := s.oldData(name)
	if len(old) == 0 {
		return "", true
	}
	more := ""
	if len(old) > 2 {
		more = fmt.Sprintf(" and %d more", len(old)-2)
		old = old[:2]
	}
	reason = fmt.Sprintf("the data of an earlier module from git '%s' is still in %s: %s%s.", name, s.home(), strings.Join(old, " "), more)
	if s.sourceGone(name) {
		reason += " The next start of agentbox removes it. Then you can use the name, or use another name now."
	} else {
		reason += " agentbox cannot read " + s.sourcesDir() + ", so no start removes it. Use another name."
	}
	return reason, false
}

// oldData gives the paths in the home directory of the data of an earlier
// Module from git <name>: the link, the pending directory, a version
// directory, or a record other than the skip record (mcp_git_old_data).
func (s *Sync) oldData(name string) []string {
	d := s.data()
	paths := []string{filepath.Join(s.linkDir(), name), s.pendingDir(name)}
	paths = append(paths, glob(filepath.Join(d, "versions", name)+".*")...)
	paths = append(paths, glob(filepath.Join(d, "records", name)+".*")...)
	var out []string
	for _, p := range paths {
		if lexists(p) && p != s.record(name, "skip") {
			out = append(out, strings.TrimPrefix(p, s.home()+"/"))
		}
	}
	return out
}

// Add writes the source file of the Module <name> with <url> and <subdir>
// (mcp_git_add). The checks come first: the name (AddNameOK) and the
// values (CheckValues). The work runs under the write lock: the sync
// removes the temporary files .add-* that a stop left. A skip record of an
// earlier Module of that name goes. The file comes in one step (a hard
// link), and never replaces a file. The TOML reader reads the file before
// that step. ok false: nothing is written, and reason gives the reason.
func (s *Sync) Add(name, url, subdir string) (reason string, ok bool) {
	if reason, ok := s.AddNameOK(name); !ok {
		return reason, false
	}
	src, reason, ok := valuesCheck(url, "", subdir, "url", "ref", "subdir")
	if !ok {
		return reason, false
	}
	if !s.takeLock() {
		return "cannot lock " + s.lockFile(), false
	}
	defer s.unlock()
	// Again under the lock: a start can write data of the name.
	if reason, ok := s.AddNameOK(name); !ok {
		return reason, false
	}
	if err := os.Remove(s.record(name, "skip")); err != nil && !os.IsNotExist(err) {
		return "cannot remove " + s.record(name, "skip"), false
	}
	dir := s.sourcesDir()
	// A TOML basic string. The normal form of the subdir has only A-Z,
	// a-z, 0-9, ".", "_", "/" and "-".
	quoted := strings.ReplaceAll(strings.ReplaceAll(src.URL, `\`, `\\`), `"`, `\"`)
	text := "# The source of MCP module " + name + ", from agentbox setup.\nurl = \"" + quoted + "\"\n"
	if src.Subdir != "" {
		text += "subdir = \"" + src.Subdir + "\"\n"
	}
	if os.MkdirAll(dir, 0o777) != nil {
		return "cannot write in " + dir, false
	}
	tmp, err := os.CreateTemp(dir, ".add-"+name+".")
	if err != nil {
		return "cannot write in " + dir, false
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.WriteString(text)
	if cerr := tmp.Close(); err != nil || cerr != nil {
		return "cannot write in " + dir, false
	}
	if why := s.sourceRefused(tmp.Name()); why != "" {
		return "url: the TOML reader refuses the value: " + why, false
	}
	file := filepath.Join(dir, name+".toml")
	beforeLink(file)
	if err := os.Link(tmp.Name(), file); err != nil {
		if lexists(file) {
			return "the source file " + file + " exists already", false
		}
		return "cannot write " + file, false
	}
	return "", true
}

// beforeLink runs just before the link of Add. A test puts a file in the
// way there.
var beforeLink = func(file string) {}

// sourceRefused gives the first error of the TOML reader for the source
// file <file>, with no path and no line, or "" when the reader takes it.
func (s *Sync) sourceRefused(file string) string {
	recs, err := toml.Read(filepath.Join(s.schemaDir(), "mcp-module-source.toml"), "mcp-module-source", file)
	if err != nil {
		return "it must be UTF-8 text with no control character"
	}
	for _, r := range recs {
		if r.Type != "error" {
			continue
		}
		return strings.TrimPrefix(r.Text+" ("+r.Key+")", "'url': ")
	}
	return ""
}
