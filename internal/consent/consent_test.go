package consent

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

const (
	tree  = "0123456789abcdef0123456789abcdef01234567"
	other = "fedcba9876543210fedcba9876543210fedcba98"
)

// install makes an installed version of the Module jira, with the link
// and the two records, as mcp_git_install writes them (remote_records,
// tests/run.sh).
func install(t *testing.T) Store {
	t.Helper()
	s := Store{Home: t.TempDir()}
	for _, d := range []string{s.LinkDir(), filepath.Join(s.DataDir(), "records"), s.versionDir("jira", tree)} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	link(t, s, "../mcp.git.d/versions/jira."+tree)
	record(t, s, "jira."+tree+".install", "URL=https://git.test/jira", "REF=", "SUBDIR=", "COMMIT="+other, "TREE="+tree)
	record(t, s, "jira."+tree+".consent", "MODULE=jira", "URL=https://git.test/jira", "SUBDIR=", "TREE="+tree, "COMMIT="+other)
	return s
}

func link(t *testing.T, s Store, text string) {
	t.Helper()
	l := filepath.Join(s.LinkDir(), "jira")
	os.Remove(l)
	if err := os.Symlink(text, l); err != nil {
		t.Fatal(err)
	}
}

func record(t *testing.T, s Store, name string, lines ...string) {
	t.Helper()
	write(t, filepath.Join(s.DataDir(), "records", name), strings.Join(lines, "\n")+"\n")
}

func write(t *testing.T, file, data string) {
	t.Helper()
	if err := os.WriteFile(file, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
}

// proofCases change one part of a good install. Prove makes a Proof only
// for "good".
var proofCases = []struct {
	name   string
	change func(t *testing.T, s Store)
}{
	{"good", func(*testing.T, Store) {}},
	{"no link", func(t *testing.T, s Store) { os.Remove(filepath.Join(s.LinkDir(), "jira")) }},
	{"link to another tree", func(t *testing.T, s Store) { link(t, s, "../mcp.git.d/versions/jira."+other) }},
	{"absolute link", func(t *testing.T, s Store) { link(t, s, s.versionDir("jira", tree)) }},
	{"link with a slash at the end", func(t *testing.T, s Store) { link(t, s, "../mcp.git.d/versions/jira."+tree+"/") }},
	{"link with an uppercase tree", func(t *testing.T, s Store) {
		link(t, s, "../mcp.git.d/versions/jira."+strings.ToUpper(tree))
	}},
	{"directory in place of the link", func(t *testing.T, s Store) {
		l := filepath.Join(s.LinkDir(), "jira")
		os.Remove(l)
		os.Mkdir(l, 0o755)
	}},
	{"link on another installed tree", func(t *testing.T, s Store) {
		// The version and the records of other are good too, as after an
		// update while a start holds the use lock (mcp_git_cleanup).
		if err := os.MkdirAll(s.versionDir("jira", other), 0o755); err != nil {
			t.Fatal(err)
		}
		record(t, s, "jira."+other+".install", "URL=https://git.test/jira", "REF=", "SUBDIR=", "COMMIT="+tree, "TREE="+other)
		record(t, s, "jira."+other+".consent", "MODULE=jira", "URL=https://git.test/jira", "SUBDIR=", "TREE="+other, "COMMIT="+tree)
		link(t, s, "../mcp.git.d/versions/jira."+other)
	}},
	{"no install record, empty URL and SUBDIR in the consent", func(t *testing.T, s Store) {
		os.Remove(filepath.Join(s.DataDir(), "records", "jira."+tree+".install"))
		record(t, s, "jira."+tree+".consent", "MODULE=jira", "URL=", "SUBDIR=", "TREE="+tree)
	}},
	{"no version directory", func(t *testing.T, s Store) { os.Remove(s.versionDir("jira", tree)) }},
	{"version directory is a link", func(t *testing.T, s Store) {
		v := s.versionDir("jira", tree)
		os.Remove(v)
		os.Mkdir(v+".real", 0o755)
		os.Symlink(v+".real", v)
	}},
	{"no consent record", func(t *testing.T, s Store) {
		os.Remove(filepath.Join(s.DataDir(), "records", "jira."+tree+".consent"))
	}},
	{"no install record", func(t *testing.T, s Store) {
		os.Remove(filepath.Join(s.DataDir(), "records", "jira."+tree+".install"))
	}},
	{"consent record is a link", func(t *testing.T, s Store) {
		f := filepath.Join(s.DataDir(), "records", "jira."+tree+".consent")
		os.Rename(f, f+".real")
		os.Symlink(f+".real", f)
	}},
	{"another module in the consent", func(t *testing.T, s Store) {
		record(t, s, "jira."+tree+".consent", "MODULE=jir", "URL=https://git.test/jira", "SUBDIR=", "TREE="+tree)
	}},
	{"another tree in the consent", func(t *testing.T, s Store) {
		record(t, s, "jira."+tree+".consent", "MODULE=jira", "URL=https://git.test/jira", "SUBDIR=", "TREE="+other)
	}},
	{"another URL in the consent", func(t *testing.T, s Store) {
		record(t, s, "jira."+tree+".consent", "MODULE=jira", "URL=https://git.test/x", "SUBDIR=", "TREE="+tree)
	}},
	{"another SUBDIR in the consent", func(t *testing.T, s Store) {
		record(t, s, "jira."+tree+".consent", "MODULE=jira", "URL=https://git.test/jira", "SUBDIR=a", "TREE="+tree)
	}},
	{"a carriage return in the consent", func(t *testing.T, s Store) {
		record(t, s, "jira."+tree+".consent", "MODULE=jira\r", "URL=https://git.test/jira", "SUBDIR=", "TREE="+tree)
	}},
	{"the last value of a key counts", func(t *testing.T, s Store) {
		record(t, s, "jira."+tree+".consent", "MODULE=x", "MODULE=jira", "URL=https://git.test/jira", "SUBDIR=", "TREE="+tree)
	}},
	{"no new line at the end", func(t *testing.T, s Store) {
		write(t, filepath.Join(s.DataDir(), "records", "jira."+tree+".consent"),
			"MODULE=jira\nURL=https://git.test/jira\n# note\nsubdir=a\nSUBDIR=\nTREE="+tree)
	}},
}

// Prove makes a Proof only when the link points to the tree and the
// records give a Consent. The Proof has the owner key and the tree.
func TestProve(t *testing.T) {
	good := map[string]bool{"good": true, "the last value of a key counts": true, "no new line at the end": true}
	for _, c := range proofCases {
		t.Run(c.name, func(t *testing.T) {
			s := install(t)
			c.change(t, s)
			p, ok := s.Prove("jira", tree)
			if ok != good[c.name] {
				t.Fatalf("Prove: ok = %v, want %v", ok, good[c.name])
			}
			if !ok {
				if !p.IsZero() {
					t.Errorf("Prove gave %+v with ok = false", p)
				}
				return
			}
			if p.OwnerKey() != "git:jira" || p.Tree() != tree || p.IsZero() || p.IsNone() {
				t.Errorf("Prove gave %+v", p)
			}
		})
	}
}

// The tree of the Module must be the tree of the link: a second version
// with a directory and good records gives no Proof while the link names
// the first one.
func TestProveOtherTree(t *testing.T) {
	s := install(t)
	if err := os.MkdirAll(s.versionDir("jira", other), 0o755); err != nil {
		t.Fatal(err)
	}
	record(t, s, "jira."+other+".install", "URL=https://git.test/jira", "REF=", "SUBDIR=", "COMMIT="+tree, "TREE="+other)
	record(t, s, "jira."+other+".consent", "MODULE=jira", "URL=https://git.test/jira", "SUBDIR=", "TREE="+other, "COMMIT="+tree)
	if _, ok := s.Consent("jira", other); !ok {
		t.Fatal("the records of the second version give no Consent")
	}
	if _, ok := s.Prove("jira", other); ok {
		t.Error("Prove made a Proof for a tree that the link does not name")
	}
	if _, ok := s.Prove("jira", tree); !ok {
		t.Error("no Proof for the tree of the link")
	}
}

// A name that is not a name of a Module gives no link and no Proof, also
// when its files exist and are good: "../jira" leaves mcp.git/.
func TestProveBadName(t *testing.T) {
	s := install(t)
	bad := "../jira"
	if err := os.Symlink("../mcp.git.d/versions/"+bad+"."+tree, filepath.Join(s.LinkDir(), bad)); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(s.versionDir(bad, tree), 0o755); err != nil {
		t.Fatal(err)
	}
	record(t, s, bad+"."+tree+".install", "URL=https://git.test/jira", "SUBDIR=", "TREE="+tree)
	record(t, s, bad+"."+tree+".consent", "MODULE="+bad, "URL=https://git.test/jira", "SUBDIR=", "TREE="+tree)
	if _, ok := s.Link(bad); ok {
		t.Error("Link gave a link for a bad name")
	}
	if _, ok := s.Consent(bad, tree); ok {
		t.Error("Consent gave a Consent for a bad name")
	}
	if _, ok := s.Prove(bad, tree); ok {
		t.Error("Prove made a Proof for a bad name")
	}
}

// Go gives the same answer as mcp_git_consent_ok of bash for each case,
// from the same files: the files keep their format.
func TestProveIsTheRuleOfBash(t *testing.T) {
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	lib, err := filepath.Abs(filepath.Join("..", "..", "lib", "mcp-git.sh"))
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range proofCases {
		t.Run(c.name, func(t *testing.T) {
			s := install(t)
			c.change(t, s)
			script := `source "$1"; USER_MCP_GIT_DIR="$2/mcp.git" USER_MCP_GIT_DATA="$2/mcp.git.d" AB_NAME_RE='^[a-z0-9][a-z0-9-]*$'
mcp_git_consent_ok jira "$USER_MCP_GIT_DATA/versions/jira.$3"`
			err := exec.Command("bash", "-c", script, "bash", lib, s.Home, tree).Run()
			_, ok := s.Prove("jira", tree)
			if bash := err == nil; bash != ok {
				t.Errorf("bash says %v (%v), Go says %v", bash, err, ok)
			}
		})
	}
}

// The consent record gives the values that the user allowed.
func TestConsentValues(t *testing.T) {
	s := install(t)
	c, ok := s.Consent("jira", tree)
	if !ok {
		t.Fatal("no consent")
	}
	if c["URL"] != "https://git.test/jira" || c["COMMIT"] != other || c["SUBDIR"] != "" {
		t.Errorf("got %v", c)
	}
}

func TestLink(t *testing.T) {
	s := install(t)
	l, ok := s.Link("jira")
	if !ok || l.Tree != tree || l.Dir != s.versionDir("jira", tree) {
		t.Errorf("got %+v, %v", l, ok)
	}
	if _, ok := s.Link("confluence"); ok {
		t.Error("a link for a name with no entry")
	}
	for _, text := range []string{"elsewhere", "../mcp.git.d/versions/jira." + tree + "x", "../mcp.git.d/versions/jira.x" + tree} {
		link(t, s, text)
		if l, ok := s.Link("jira"); !ok || l != (Link{}) {
			t.Errorf("the link %s: got %+v, %v", text, l, ok)
		}
	}
}

func TestNoneAndZero(t *testing.T) {
	if !None().IsNone() || None().IsZero() || None().Tree() != "" {
		t.Error("None")
	}
	if !(Proof{}).IsZero() || (Proof{}).IsNone() {
		t.Error("Proof{}")
	}
}
