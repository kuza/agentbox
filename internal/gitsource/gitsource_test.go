package gitsource

import (
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kuza/agentbox/internal/sources"
)

// The tests of seam 1 (tests/run.sh, test_mcp_git_*) own most rules of
// this package. The tests here help the work on the package. Some rules
// have only a test here, because seam 1 cannot reach them in a stable
// way: the timeout of git, a process that git leaves, the environment of
// git, and a fault of the reader of the Manifest.

func TestValuesCheck(t *testing.T) {
	cases := []struct {
		url, ref, sub string
		ok            bool
		want          string
	}{
		{"https://git.test/jira", "", "", true, ""},
		{"git@git.test:jira", "main", "/mcp//jira/", true, ""},
		{"ssh://git.test:22/jira", "", ".", true, ""},
		{"https://tok@git.test/jira", "", "", false, "u: the URL has a user name, a password or a token before '@': agentbox does not keep secrets in a source file; remove the part before '@', and use a git credential helper"},
		{"user:pw@git.test:jira", "", "", false, "u: the URL has a password or a token (user:password@): agentbox does not keep secrets in a source file; use a git credential helper or an ssh key"},
		{"/srv/jira", "", "", false, "u: '/srv/jira' is not a URL that agentbox accepts: use https://, ssh:// or user@host:path"},
		{"https://-x/jira", "", "", false, "u: 'https://-x/jira' is not a URL that agentbox accepts: use https://, ssh:// or user@host:path"},
		{"https://git.test/jira", "-x", "", false, "r: '-x' must not start with '-'"},
		{"https://git.test/jira", "", "a/../b", false, "s 'a/../b' must not have a '..' part"},
	}
	for _, c := range cases {
		src, why, ok := valuesCheck(c.url, c.ref, c.sub, "u", "r", "s")
		if ok != c.ok || why != c.want {
			t.Errorf("valuesCheck(%q, %q, %q) = %v %q, want %v %q", c.url, c.ref, c.sub, ok, why, c.ok, c.want)
		}
		if ok && c.sub == "/mcp//jira/" && src.Subdir != "mcp/jira" {
			t.Errorf("subdir %q, want mcp/jira", src.Subdir)
		}
	}
}

func TestLists(t *testing.T) {
	for _, c := range []struct {
		list, name   string
		inMCP, inSet bool
	}{
		{"jira", "jira", true, true},
		{"a,jira b", "jira", true, true},
		{"jira-x", "jira", false, false},
		{"xjira", "jira", false, false},
		{"", "jira", false, false},
		{"a\tjira", "jira", false, true},
	} {
		if got := inList(c.list, c.name); got != c.inMCP {
			t.Errorf("inList(%q, %q) = %v", c.list, c.name, got)
		}
		if got := inSetting(c.list, c.name); got != c.inSet {
			t.Errorf("inSetting(%q, %q) = %v", c.list, c.name, got)
		}
	}
}

func TestCloneError(t *testing.T) {
	if got := cloneError("Cloning\nerror: one\nerror: two\n"); got != "error: one" {
		t.Errorf("got %q", got)
	}
	if got := cloneError("fatal: no\n  \n"); got != "fatal: no" {
		t.Errorf("got %q", got)
	}
}

// The state table of a name, with no git: the records of an installed
// version, a pending version, and a removed source file.
func TestState(t *testing.T) {
	home := t.TempDir()
	scripts := t.TempDir()
	s := New(home, scripts, os.Stdout, os.Stderr)
	if err := os.MkdirAll(filepath.Join(scripts, "lib", "toml-schema"), 0o777); err != nil {
		t.Fatal(err)
	}
	schema, err := os.ReadFile("../../lib/toml-schema/mcp-module-source.toml")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scripts, "lib", "toml-schema", "mcp-module-source.toml"), schema, 0o666); err != nil {
		t.Fatal(err)
	}
	write := func(p, text string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(p), 0o777); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(text), 0o666); err != nil {
			t.Fatal(err)
		}
	}
	if _, ok := s.state("jira"); ok {
		t.Fatal("a Module from git with no file")
	}
	write(filepath.Join(home, "mcp-modules.local.d", "jira.toml"), "url = \"https://git.test/jira\"\n")
	if st, _ := s.state("jira"); st.State != "not installed" || st.Origin != "https://git.test/jira" {
		t.Fatalf("state %+v", st)
	}
	tree, commit := "0123456789abcdef0123456789abcdef01234567", "89abcdef0123456789abcdef0123456789abcdef"
	d := filepath.Join(home, "mcp.git.d")
	write(filepath.Join(d, "pending", "jira", "module.toml"), "format = 1\n")
	write(filepath.Join(d, "records", "jira.pending"), "URL=https://git.test/jira\nREF=\nSUBDIR=\nCOMMIT="+commit+"\nTREE="+tree+"\n")
	if st, _ := s.state("jira"); st.State != "not allowed yet" {
		t.Fatalf("state %+v", st)
	}
	write(filepath.Join(d, "versions", "jira."+tree, "module.toml"), "format = 1\n")
	write(filepath.Join(d, "records", "jira."+tree+".install"), "URL=https://git.test/jira\nREF=\nSUBDIR=\nCOMMIT="+commit+"\nTREE="+tree+"\n")
	write(filepath.Join(d, "records", "jira."+tree+".consent"), "MODULE=jira\nURL=https://git.test/jira\nSUBDIR=\nTREE="+tree+"\nCOMMIT="+commit+"\n")
	if err := os.MkdirAll(filepath.Join(home, "mcp.git"), 0o777); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../mcp.git.d/versions/jira."+tree, filepath.Join(home, "mcp.git", "jira")); err != nil {
		t.Fatal(err)
	}
	if st, _ := s.state("jira"); st.State != "update waits" || st.Origin != "https://git.test/jira, commit 89abcde" {
		t.Fatalf("state %+v", st)
	}
	if s.skipped("jira") {
		t.Fatal("skipped with no skip record")
	}
	write(filepath.Join(d, "records", "jira.skip"), "MODULE=jira\nURL=https://git.test/jira\nSUBDIR=\nTREE="+tree+"\nCOMMIT="+commit+"\n")
	if !s.skipped("jira") {
		t.Fatal("not skipped")
	}
	os.Remove(filepath.Join(home, "mcp-modules.local.d", "jira.toml"))
	if st, _ := s.state("jira"); st.State != "removed" {
		t.Fatalf("state %+v", st)
	}
	if got := s.removalNames(); len(got) != 1 || got[0] != "jira" {
		t.Fatalf("removal names %v", got)
	}
}

// fakeGit puts a script named git first in PATH.
func fakeGit(t *testing.T, script string) {
	t.Helper()
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "git"), []byte("#!/bin/sh\n"+script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))
}

// A "[", "]" or "*" in the home path is not a pattern (review F2).
func TestGlobPlainDir(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "h[1]*")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"b.toml", "a.toml", ".add-x", ".x.toml", "c.txt"} {
		if err := os.WriteFile(filepath.Join(dir, f), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	got := glob(filepath.Join(dir, "*.toml"))
	want := []string{filepath.Join(dir, "a.toml"), filepath.Join(dir, "b.toml")}
	if !slices.Equal(got, want) {
		t.Errorf("glob *.toml = %q, want %q", got, want)
	}
	if got := glob(filepath.Join(dir, ".add-*")); !slices.Equal(got, []string{filepath.Join(dir, ".add-x")}) {
		t.Errorf("glob .add-* = %q", got)
	}
	if got := glob(filepath.Join(dir, "none", "*")); got != nil {
		t.Errorf("glob of a missing directory = %q", got)
	}
}

// A process that git leaves keeps the pipe open: a git call with status 0
// still succeeds (review F4).
func TestGitLeftProcess(t *testing.T) {
	pidFile := filepath.Join(t.TempDir(), "pid")
	fakeGit(t, "echo out\nsleep 5 &\necho $! > "+pidFile+"\nexit 0\n")
	t.Cleanup(func() {
		if b, err := os.ReadFile(pidFile); err == nil {
			if pid, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil {
				_ = syscall.Kill(pid, syscall.SIGKILL)
			}
		}
	})
	old := gitWaitDelay
	gitWaitDelay = 200 * time.Millisecond
	t.Cleanup(func() { gitWaitDelay = old })
	s := New(t.TempDir(), t.TempDir(), io.Discard, io.Discard)
	got, ok := s.git(nil, "", nil, "rev-parse").line()
	if !ok || got != "out" {
		t.Errorf("git = %q %v, want out true", got, ok)
	}
}

// git stops a call after GitTimeout, and gives errTimeout.
func TestGitTimeout(t *testing.T) {
	fakeGit(t, "exec sleep 30\n")
	old := GitTimeout
	GitTimeout = 300 * time.Millisecond
	t.Cleanup(func() { GitTimeout = old })
	s := New(t.TempDir(), t.TempDir(), io.Discard, io.Discard)
	start := time.Now()
	r := s.git(nil, "", nil, "clone")
	if r.err != errTimeout {
		t.Errorf("err = %v, want errTimeout", r.err)
	}
	if d := time.Since(start); d > 4*time.Second {
		t.Errorf("the call took %v", d)
	}
}

// git runs with no variable that names a repository, and with no hooks.
func TestGitEnvAndConfig(t *testing.T) {
	fakeGit(t, "echo \"$*\"\necho \"dir=${GIT_DIR-unset} work=${GIT_WORK_TREE-unset} prompt=$GIT_TERMINAL_PROMPT\"\npwd\n")
	t.Setenv("GIT_DIR", "/elsewhere/.git")
	t.Setenv("GIT_WORK_TREE", "/elsewhere")
	t.Setenv("GIT_TERMINAL_PROMPT", "1")
	s := New(t.TempDir(), t.TempDir(), io.Discard, io.Discard)
	got, ok := s.git(nil, "/r.git", nil, "fetch").line()
	if !ok {
		t.Fatal("git failed")
	}
	lines := strings.Split(got, "\n")
	if len(lines) != 3 {
		t.Fatalf("output %q", got)
	}
	for _, want := range []string{"--git-dir=/r.git ", "-c core.hooksPath=/dev/null ", "-c core.fsmonitor=false ",
		"-c transfer.fsckObjects=true ", "-c fetch.fsckObjects=true ", " fetch"} {
		if !strings.Contains(lines[0]+" ", want) {
			t.Errorf("arguments %q lack %q", lines[0], want)
		}
	}
	if lines[1] != "dir=unset work=unset prompt=0" {
		t.Errorf("environment %q", lines[1])
	}
	if lines[2] != "/" {
		t.Errorf("working directory %q", lines[2])
	}
}

// pendingSetup makes a pending version of jira with the files, and its
// record.
func pendingSetup(t *testing.T, files map[string]string) (*Sync, *strings.Builder) {
	t.Helper()
	var errOut strings.Builder
	s := New(t.TempDir(), t.TempDir(), io.Discard, &errOut)
	dir := s.pendingDir("jira")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	for f, text := range files {
		if err := os.WriteFile(filepath.Join(dir, f), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.MkdirAll(filepath.Dir(s.record("jira", "pending")), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeRecord(s.record("jira", "pending"), "URL", "https://git.test/jira"); err != nil {
		t.Fatal(err)
	}
	return s, &errOut
}

// A fault of the reader (status 3, here: no schema) keeps the pending
// version.
func TestPendingLoadReaderFault(t *testing.T) {
	s, errOut := pendingSetup(t, map[string]string{"module.toml": "format = 1\n"})
	if s.pendingLoad("jira") {
		t.Fatal("pendingLoad = true")
	}
	if !strings.Contains(errOut.String(), "cannot read the pending version of module 'jira' (") ||
		!strings.Contains(errOut.String(), "the reader of the manifest failed): it waits") {
		t.Errorf("warning %q", errOut.String())
	}
	if !sources.IsFile(filepath.Join(s.pendingDir("jira"), "module.toml")) || !sources.IsFile(s.record("jira", "pending")) {
		t.Error("the pending version is gone")
	}
}

// A pending version with only mcp.sh has the old format: it goes, and the
// next start fetches again (review F5).
func TestPendingLoadOldFormat(t *testing.T) {
	s, errOut := pendingSetup(t, map[string]string{"mcp.sh": "true\n"})
	if s.pendingLoad("jira") {
		t.Fatal("pendingLoad = true")
	}
	if want := "agentbox: warning: https://git.test/jira: the manifest of module 'jira' fails a check (old format: see README, Converting a module); agentbox does not install module 'jira'\n"; errOut.String() != want {
		t.Errorf("warning %q, want %q", errOut.String(), want)
	}
	if lexists(s.pendingDir("jira")) || lexists(s.record("jira", "pending")) {
		t.Error("the pending version stays")
	}
}
