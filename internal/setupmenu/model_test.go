package setupmenu

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// Seam 3: a scenario of keys gives a state of the menu, with no terminal.
// The values and the checks have their tests at seam 1 (the piped
// test_setup_* tests in tests/run.sh). These tests cover the keys and the
// focus.

// fixture makes the description files of the sections, and a Model with
// the first number first.
func fixture(t *testing.T, first int, file, pending map[string]string) *Model {
	t.Helper()
	root := t.TempDir()
	home := filepath.Join(root, "home")
	write := func(path, text string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(root, "egress.d/anthropic.toml"), "hosts = [\"api.anthropic.com\"]\n")
	write(filepath.Join(root, "egress.d/go.toml"), "hosts = [\"proxy.golang.org\"]\n")
	write(filepath.Join(home, "egress.local.d/corp.toml"), "hosts = [\"corp.example\"]\n")
	write(filepath.Join(root, "skills.d/one.toml"), "url = \"https://example.com/one\"\n")
	write(filepath.Join(home, "pi-extensions.local.d/ext.toml"), "url = \"https://example.com/ext\"\n")
	schema, err := filepath.Abs("../../lib/toml-schema")
	if err != nil {
		t.Fatal(err)
	}
	p := Places{
		SchemaDir: schema, Home: home, EgressDefault: "anthropic go",
		Skills:       []string{filepath.Join(home, "skills.local.d"), filepath.Join(root, "skills.d")},
		PiExtensions: []string{filepath.Join(home, "pi-extensions.local.d"), filepath.Join(root, "pi-extensions.d")},
		Egress:       []string{filepath.Join(home, "egress.local.d"), filepath.Join(root, "egress.d")},
	}
	m, err := New(p, first, file, pending)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// number gives the number of the entry with the name or the key.
func number(t *testing.T, m *Model, name string) string {
	t.Helper()
	for _, it := range m.Items() {
		if it.Name == name || strings.HasPrefix(it.Text, name+"=") || strings.HasPrefix(it.Text, name+":") {
			return strconv.Itoa(it.Number)
		}
	}
	t.Fatalf("no entry %s", name)
	return ""
}

func noFocus(t *testing.T, m *Model) {
	t.Helper()
	if k, ok := m.Focus(); ok {
		t.Fatalf("the question for %s has the focus", k)
	}
}

// A refused value keeps the focus on its question. A good value gives the
// focus back to the menu.
func TestQuestionKeepsFocus(t *testing.T) {
	m := fixture(t, 1, nil, nil)
	if msg := m.Act(number(t, m, "AB_LLM_LOCAL_PORT"), ""); msg != nil {
		t.Fatalf("messages %q", msg)
	}
	if k, ok := m.Focus(); !ok || k != "AB_LLM_LOCAL_PORT" {
		t.Fatalf("focus %q %v", k, ok)
	}
	for _, bad := range []string{"80", "99999", "0800", "8o80"} {
		if msg := m.Answer(bad); len(msg) != 1 {
			t.Errorf("%q: messages %q", bad, msg)
		}
		if k, ok := m.Focus(); !ok || k != "AB_LLM_LOCAL_PORT" {
			t.Fatalf("%q: the focus went to %q %v", bad, k, ok)
		}
	}
	if msg := m.Answer(" 8080\t"); msg != nil {
		t.Fatalf("messages %q", msg)
	}
	noFocus(t, m)
	if got := m.Pending()["AB_LLM_LOCAL_PORT"]; got != "set 8080" {
		t.Errorf("change %q", got)
	}
	if !strings.HasPrefix(itemText(m, "AB_LLM_LOCAL_PORT"), "AB_LLM_LOCAL_PORT=8080 ") {
		t.Errorf("the line does not show the new value: %q", itemText(m, "AB_LLM_LOCAL_PORT"))
	}
}

func itemText(m *Model, key string) string {
	for _, it := range m.Items() {
		if strings.HasPrefix(it.Text, key) {
			return it.Text
		}
	}
	return ""
}

// Enter keeps the value, "-" unsets it, and the end of the input ends the
// question with no change.
func TestQuestionEnterDashEnd(t *testing.T) {
	m := fixture(t, 1, map[string]string{"AB_SERVICES": "set redis"}, nil)
	n := number(t, m, "AB_SERVICES")
	m.Act(n, "")
	if p := m.Prompt(); p != "  AB_SERVICES (your dev containers the agent may reach, e.g. redis postgres) [redis]; Enter keeps it, - unsets: " {
		t.Errorf("prompt %q", p)
	}
	m.Answer("  ")
	noFocus(t, m)
	if len(m.Pending()) != 0 {
		t.Errorf("Enter changed %v", m.Pending())
	}
	m.Act(n, "")
	m.Answer("-")
	if got := m.Pending()["AB_SERVICES"]; got != "unset" {
		t.Errorf("- gave %q", got)
	}
	m.Act(n, "")
	m.Cancel()
	noFocus(t, m)
	if got := m.Pending()["AB_SERVICES"]; got != "unset" {
		t.Errorf("the end of the input changed it to %q", got)
	}
	// The value of the file again: no change.
	m.Act(n, "")
	m.Answer("redis")
	if len(m.Pending()) != 0 {
		t.Errorf("the value of the file is a change: %v", m.Pending())
	}
}

// The keys e and a, and numbers that are no entry, change nothing and give
// no focus. A number with zeros first is the same number.
func TestKeys(t *testing.T) {
	m := fixture(t, 3, nil, nil)
	one := number(t, m, "one")
	if one != "3" {
		t.Fatalf("the first entry has the number %s, not 3", one)
	}
	cases := []struct{ n, cmd, want string }{
		{one, "e", "  e is for MCP modules; 3 is not one"},
		{one, "a", "  a is for the modules from git; 3 is not one"},
		{"2", "", "no entry 2"},
		{"0", "", "no entry 0"},
		{"99", "e", "no entry 99"},
		{"1234567890123", "", "no entry 1234567890123"},
		{"0" + number(t, m, "AB_SERVICES"), "a", "  a is for the modules from git; 0" + number(t, m, "AB_SERVICES") + " is not one"},
	}
	for _, c := range cases {
		msg := m.Act(c.n, c.cmd)
		if len(msg) != 1 || msg[0] != c.want {
			t.Errorf("%s %s: messages %q, want %q", c.cmd, c.n, msg, c.want)
		}
		noFocus(t, m)
	}
	m.Act("00"+one, "")
	if got := m.Pending()["AB_SKILLS"]; got != "set one" {
		t.Errorf("a number with zeros first: %q", got)
	}
	if len(m.Pending()) != 1 {
		t.Errorf("changes %v", m.Pending())
	}
}

// A toggle and a toggle back are no change, also for a list with a default
// and a flag that is on when it is not set.
func TestToggleBack(t *testing.T) {
	m := fixture(t, 1, nil, nil)
	for _, name := range []string{"one", "ext", "corp", "go", "AB_TRIVY", "AB_CHECK_UPDATES"} {
		n := number(t, m, name)
		m.Act(n, "")
		if len(m.Pending()) != 1 {
			t.Errorf("%s: changes %v", name, m.Pending())
		}
		m.Act(n, "")
		if len(m.Pending()) != 0 {
			t.Errorf("%s: toggled back, changes %v", name, m.Pending())
		}
		noFocus(t, m)
	}
	if msg := m.Act(number(t, m, "anthropic"), ""); len(msg) != 1 || !strings.Contains(msg[0], "Claude Code does not start without anthropic") {
		t.Errorf("anthropic off: messages %q", msg)
	}
	if got := m.Pending()["AB_EGRESS"]; got != "set go" {
		t.Errorf("AB_EGRESS %q", got)
	}
}

// The line view: the sections with their headers, and the questions as
// prompts. A refused value asks again.
func TestLineView(t *testing.T) {
	m := fixture(t, 2, map[string]string{"AB_SKILLS": "set one", "AB_TRIVY": "set 0"}, map[string]string{"AB_UPDATE_EVERY": "set 60"})
	var b strings.Builder
	if err := WriteSections(&b, m); err != nil {
		t.Fatal(err)
	}
	want := `Skill sources (AB_SKILLS)
  2 [x] one            https://example.com/one
pi extensions (AB_PI_EXTENSIONS; code that pi runs: read it first)
  3 [ ] ext            (yours) https://example.com/ext
Hosts the agent may reach (AB_EGRESS)
  4 [x] anthropic      api.anthropic.com
  5 [ ] corp           (yours) corp.example
  6 [x] go             proxy.golang.org
Other settings
  7 [ ]                AB_TRIVY: Trivy in the box (rebuilds the image)
  8                    AB_SERVICES=  (your dev containers the agent may reach, e.g. redis postgres)
  9                    AB_FORWARD=  (services outside the box, e.g. db=db.test.example:5432)
 10                    AB_LLM_LOCAL_PORT=  (port of a model server on 127.0.0.1 of this computer, e.g. 8080)
 11                    AB_PYTHON_VERSIONS=  (Python versions in the image, e.g. 3.12 3.13)
 12                    AB_GO_VERSION=  (Go version in the image (empty: latest))
 13                    AB_GOLANGCI_LINT_VERSION=  (golangci-lint version (empty: latest))
 14                    AB_GRAPHIFY_EXTRAS=  (graphify extras, e.g. [terraform])
 15                    AB_UPDATE_EVERY=60  (seconds between update checks (default 21600))
 16 [x]                AB_CHECK_UPDATES: update checks before a session (images, skills, modules from git)
`
	if b.String() != want {
		t.Errorf("sections:\n%s\nwant:\n%s", b.String(), want)
	}
	b.Reset()
	in := &lines{l: []string{"1x", "120"}}
	if err := RunAct(m, "15", "", in, &b); err != nil {
		t.Fatal(err)
	}
	prompt := "  AB_UPDATE_EVERY (seconds between update checks (default 21600)) [60]; Enter keeps it, - unsets: "
	if got := b.String(); got != prompt+"  a number of seconds\n"+prompt {
		t.Errorf("output %q", got)
	}
	if got := m.Pending()["AB_UPDATE_EVERY"]; got != "set 120" {
		t.Errorf("change %q", got)
	}
	// The input ends: no change, and no focus.
	b.Reset()
	if err := RunAct(m, "15", "", &lines{}, &b); err != nil {
		t.Fatal(err)
	}
	noFocus(t, m)
	if got := m.Pending()["AB_UPDATE_EVERY"]; got != "set 120" {
		t.Errorf("change after the end of the input %q", got)
	}
}

type lines struct{ l []string }

func (r *lines) ReadLine() (string, bool) {
	if len(r.l) == 0 {
		return "", false
	}
	s := r.l[0]
	r.l = r.l[1:]
	return s, true
}

// trimSpace follows [:space:] of bash: in a UTF-8 locale, also the other
// spaces of the C library, but not U+00A0.
func TestTrimSpace(t *testing.T) {
	t.Setenv("LC_ALL", "C")
	if got := trimSpace("\u3000 a\t\v"); got != "\u3000 a" {
		t.Errorf("C: %q", got)
	}
	t.Setenv("LC_ALL", "C.UTF-8")
	if got := trimSpace("\u3000 a\u00a0\u2003"); got != "a\u00a0" {
		t.Errorf("C.UTF-8: %q", got)
	}
}
