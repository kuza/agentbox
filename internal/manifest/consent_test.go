package manifest

import (
	"os"
	"path/filepath"
	"testing"
	"testing/fstest"

	"github.com/kuza/agentbox/internal/consent"
)

// installed installs the Module tracker from git into a new agentbox home,
// with a link and the records of a Consent. It gives the store and the
// Module that Load read from the version directory.
func installed(t *testing.T, text string) (consent.Store, *Module) {
	t.Helper()
	s := consent.Store{Home: t.TempDir()}
	stage := filepath.Join(s.DataDir(), "tmp", "tracker")
	if err := os.MkdirAll(stage, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stage, "module.toml"), []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	tree := loadGitDir(t, stage).Tree()
	dir := filepath.Join(s.DataDir(), "versions", "tracker."+tree)
	records := filepath.Join(s.DataDir(), "records", "tracker."+tree)
	for _, d := range []string{filepath.Dir(dir), filepath.Dir(records), s.LinkDir()} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Rename(stage, dir); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../mcp.git.d/versions/tracker."+tree, filepath.Join(s.LinkDir(), "tracker")); err != nil {
		t.Fatal(err)
	}
	commit := "COMMIT=0123456789abcdef0123456789abcdef01234567\n"
	if err := os.WriteFile(records+".install", []byte("URL=https://git.test/tracker\nREF=\nSUBDIR=\n"+commit+"TREE="+tree+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(records+".consent", []byte("MODULE=tracker\nURL=https://git.test/tracker\nSUBDIR=\nTREE="+tree+"\n"+commit), 0o644); err != nil {
		t.Fatal(err)
	}
	return s, loadGitDir(t, dir)
}

func loadGitDir(t *testing.T, dir string) *Module {
	t.Helper()
	m, err := Load(os.DirFS(dir), Source{Name: "tracker", Origin: Git, Dir: dir, SchemaDir: schemaDir})
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func wantNoConsent(t *testing.T, what string, p *Problem) {
	t.Helper()
	if p == nil {
		t.Errorf("%s: allowed", what)
		return
	}
	if p.Code != "no-consent" || p.Kind != Consent || p.Effect != TakeAway {
		t.Errorf("%s: got %+v", what, p)
	}
}

// Code of a Module from git runs only with a Proof of the Consent to its
// tree. The zero Proof, None and a Proof of another tree fail.
func TestAllowedNeedsTheProofOfTheTree(t *testing.T) {
	s, m := installed(t, "format = 1\n"+server)
	p, ok := s.Prove(m.Name(), m.Tree())
	if !ok {
		t.Fatal("no Proof for the installed version")
	}
	if pr := m.Allowed(p); pr != nil {
		t.Errorf("the Proof of the tree: %+v", pr)
	}
	wantNoConsent(t, "the zero Proof", m.Allowed(consent.Proof{}))
	wantNoConsent(t, "None", m.Allowed(consent.None()))
	if pr := m.Allowed(consent.Proof{}); pr.Text != NotAllowedText {
		t.Errorf("text %q", pr.Text)
	}

	// A second version: the Proof of the first version fails for it.
	s2, m2 := installed(t, "format = 1\n[[servers]]\nname = \"tracker\"\nurl = \"https://mcp.tracker.example/v2\"\n")
	if m2.Tree() == m.Tree() {
		t.Fatal("the two versions have the same tree")
	}
	wantNoConsent(t, "a Proof for another tree", m2.Allowed(p))
	p2, ok := s2.Prove(m2.Name(), m2.Tree())
	if !ok {
		t.Fatal("no Proof for the second version")
	}
	wantNoConsent(t, "a Proof for another tree", m.Allowed(p2))

	// A Module with the same files but another name: another owner key.
	other, err := Load(os.DirFS(filepath.Join(s.DataDir(), "versions", "tracker."+m.Tree())),
		Source{Name: "jira", Origin: Git, SchemaDir: schemaDir})
	if err != nil {
		t.Fatal(err)
	}
	if other.Tree() != m.Tree() {
		t.Fatal("the same files give another tree")
	}
	wantNoConsent(t, "a Proof of another Module", other.Allowed(p))
}

// A Module that is not from git takes None. It refuses the zero Proof and
// a Proof of a Module from git.
func TestAllowedForOtherModules(t *testing.T) {
	s, g := installed(t, "format = 1\n"+server)
	p, ok := s.Prove(g.Name(), g.Tree())
	if !ok {
		t.Fatal("no Proof")
	}
	for _, origin := range []Origin{Shared, Local} {
		m := load(t, fstest.MapFS{"module.toml": file("format = 1\n" + server)}, origin)
		if pr := m.Allowed(consent.None()); pr != nil {
			t.Errorf("origin %v, None: %+v", origin, pr)
		}
		wantNoConsent(t, "the zero Proof", m.Allowed(consent.Proof{}))
		wantNoConsent(t, "a Proof of a Module from git", m.Allowed(p))
	}
}
