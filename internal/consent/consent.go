// Package consent reads the links and the records of the Modules from git,
// and makes a Proof of the Consent to one version. It also takes the use
// lock (uselock.go).
//
// The files are the files of lib/mcp-git.sh, in the agentbox home:
//
//	mcp.git/<name>                         a link with the exact text
//	                                       ../mcp.git.d/versions/<name>.<tree>
//	mcp.git.d/versions/<name>.<tree>/      the files of an installed version
//	mcp.git.d/records/<name>.<tree>.install   URL, REF, SUBDIR, COMMIT, TREE
//	mcp.git.d/records/<name>.<tree>.consent   MODULE, URL, SUBDIR, TREE, COMMIT
//	mcp.git.d/use.lock                     the use lock
//
// This package only reads these files. Package gitsource writes them, and
// their format does not change. The rules are the rules of
// mcp_git_link_tree, mcp_git_record, mcp_git_pair_ok and
// mcp_git_consent_ok.
package consent

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/kuza/agentbox/internal/sources"
)

// Proof shows that the user gave a Consent to one tree of one Module. Only
// this package makes a Proof that is not zero: Store.Prove for a Module
// from git, and None for a Module that is not from git. The zero Proof{}
// proves nothing.
type Proof struct {
	owner string // the owner key: git:<name>
	tree  string
	none  bool
}

// None gives the Proof of a Module that is not from git. Such a Module
// needs no Consent. A Module from git refuses this Proof.
func None() Proof { return Proof{none: true} }

// IsZero is true for the zero Proof{}.
func (p Proof) IsZero() bool { return p == Proof{} }

// IsNone is true for the Proof of None.
func (p Proof) IsNone() bool { return p.none }

// OwnerKey gives the owner key of the Module ("git:<name>"). It is empty
// for None and for the zero Proof.
func (p Proof) OwnerKey() string { return p.owner }

// Tree gives the git tree id that the Consent covers. It is empty for None
// and for the zero Proof.
func (p Proof) Tree() string { return p.tree }

// Store gives the files of the Modules from git in the agentbox home
// (AB_HOME_DIR, lib/paths.sh).
type Store struct {
	Home string
}

// LinkDir gives the directory of the links (USER_MCP_GIT_DIR).
func (s Store) LinkDir() string { return filepath.Join(s.Home, "mcp.git") }

// DataDir gives the directory of the versions, the records and the locks
// (USER_MCP_GIT_DATA).
func (s Store) DataDir() string { return filepath.Join(s.Home, "mcp.git.d") }

var treeRE = regexp.MustCompile(`^[0-9a-f]{40}$`)

// Link is the link mcp.git/<name>.
type Link struct {
	// Tree is the tree of the link. It is empty when the link does not
	// have the exact form ../mcp.git.d/versions/<name>.<tree>.
	Tree string
	// Dir is the version directory of the link. It is empty when Tree is
	// empty, or when the directory does not exist or is a link.
	Dir string
}

// Link reads the link of the Module <name> (mcp_git_link_read). ok is
// false when there is no entry mcp.git/<name>, or when name is not a name
// of a Module. A Link with no Dir gives no Consent.
func (s Store) Link(name string) (link Link, ok bool) {
	if !sources.NameRE.MatchString(name) {
		return Link{}, false
	}
	path := filepath.Join(s.LinkDir(), name)
	if _, err := os.Lstat(path); err != nil {
		return Link{}, false
	}
	text, err := os.Readlink(path)
	if err != nil {
		return Link{}, true
	}
	tree, found := strings.CutPrefix(text, "../mcp.git.d/versions/"+name+".")
	if !found || !treeRE.MatchString(tree) {
		return Link{}, true
	}
	link.Tree = tree
	dir := s.versionDir(name, tree)
	if info, err := os.Lstat(dir); err == nil && info.IsDir() {
		link.Dir = dir
	}
	return link, true
}

func (s Store) versionDir(name, tree string) string {
	return filepath.Join(s.DataDir(), "versions", name+"."+tree)
}

// Record is a record file: the value of each key. A key that is in the
// file two times has the last value.
type Record map[string]string

var recordKeyRE = regexp.MustCompile(`^[A-Z]+=`)

// ReadRecord reads a record file (mcp_git_record). Each line KEY=value
// gives one item. A line that does not start with KEY= is not used. The
// last line counts also with no new line at its end. ok is false when the
// file is not a regular file that agentbox can read; a link is not a
// regular file. The record is data: nothing in it runs.
func ReadRecord(file string) (r Record, ok bool) {
	info, err := os.Lstat(file)
	if err != nil || !info.Mode().IsRegular() {
		return nil, false
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return nil, false
	}
	r = Record{}
	// A split at "\n" only, as read of bash: a "\r" stays in the value.
	for line := range strings.SplitSeq(string(data), "\n") {
		if !recordKeyRE.MatchString(line) {
			continue
		}
		key, value, _ := strings.Cut(line, "=")
		r[key] = value
	}
	return r, true
}

// Consent gives the consent record of the tree <tree> of the Module
// <name>, when the records of that tree give a Consent (mcp_git_pair_ok):
//   - the install record and the consent record exist;
//   - the consent record has the name and the tree;
//   - its URL and SUBDIR are the ones of the install record.
//
// The consent record holds the values that the user allowed: MODULE,
// URL, SUBDIR, TREE and COMMIT.
func (s Store) Consent(name, tree string) (Record, bool) {
	if !sources.NameRE.MatchString(name) || !treeRE.MatchString(tree) {
		return nil, false
	}
	base := filepath.Join(s.DataDir(), "records", name+"."+tree)
	c, ok := ReadRecord(base + ".consent")
	if !ok {
		return nil, false
	}
	i, ok := ReadRecord(base + ".install")
	if !ok {
		return nil, false
	}
	if c["MODULE"] != name || c["TREE"] != tree || c["URL"] != i["URL"] || c["SUBDIR"] != i["SUBDIR"] {
		return nil, false
	}
	return c, true
}

// Prove makes the Proof of the Consent to the tree <tree> of the Module
// from git <name> (mcp_git_consent_ok). <tree> is the tree that
// manifest.Load computed from the files that it read. ok is true only
// when these are all true:
//   - the link of <name> points to the version directory of <tree>, and
//     that directory exists;
//   - the records of <tree> give a Consent (Consent).
//
// Prove reads the link and the records each time.
func (s Store) Prove(name, tree string) (Proof, bool) {
	link, ok := s.Link(name)
	if !ok || link.Dir == "" || link.Tree != tree {
		return Proof{}, false
	}
	if _, ok := s.Consent(name, tree); !ok {
		return Proof{}, false
	}
	return Proof{owner: "git:" + name, tree: tree}, true
}
