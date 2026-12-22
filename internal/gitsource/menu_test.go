package gitsource

import (
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"testing"
)

// A file of the name that comes after the checks, before the link, stays:
// Add does not replace it. Seam 1 cannot reach this moment (ticket 23).
func TestAddKeepsAFileThatComes(t *testing.T) {
	home := t.TempDir()
	s := New(home, filepath.Join("..", ".."), io.Discard, io.Discard)
	file := filepath.Join(home, "mcp-modules.local.d", "race.toml")
	old := beforeLink
	beforeLink = func(string) {
		if err := os.WriteFile(file, []byte("url = \"x\"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	defer func() { beforeLink = old }()
	reason, ok := s.Add("race", "https://git.test/race", "")
	if ok || reason != "the source file "+file+" exists already" {
		t.Fatalf("Add = %v %q", ok, reason)
	}
	if data, _ := os.ReadFile(file); string(data) != "url = \"x\"\n" {
		t.Errorf("the file changed: %q", data)
	}
	list, _ := os.ReadDir(filepath.Dir(file))
	if len(list) != 1 {
		t.Errorf("the directory has %d entries, want only race.toml", len(list))
	}
}

// Add writes the source file with the URL and the normal form of the
// subdir, and removes a skip record of the name.
func TestAddWrites(t *testing.T) {
	home := t.TempDir()
	s := New(home, filepath.Join("..", ".."), io.Discard, io.Discard)
	skip := s.record("jira", "skip")
	if err := os.MkdirAll(filepath.Dir(skip), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(skip, []byte("MODULE=jira\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if reason, ok := s.Add("jira", `https://git.test/a"b`, "/mcp//jira/"); !ok {
		t.Fatalf("Add: %s", reason)
	}
	data, err := os.ReadFile(filepath.Join(home, "mcp-modules.local.d", "jira.toml"))
	want := "# The source of MCP module jira, from agentbox setup.\nurl = \"https://git.test/a\\\"b\"\nsubdir = \"mcp/jira\"\n"
	if err != nil || string(data) != want {
		t.Errorf("the file: %q %v, want %q", data, err, want)
	}
	if _, err := os.Lstat(skip); !os.IsNotExist(err) {
		t.Errorf("the skip record stays: %v", err)
	}
}

// Watch takes SIGINT also when it is ignored (a job in the background of
// bash). After the stop, SIGINT is ignored again, and signal.Ignored
// says so: a later hidden read of agentbox setup must not take it.
func TestWatchIgnoresSIGINTAgain(t *testing.T) {
	signal.Ignore(syscall.SIGINT)
	defer signal.Reset(syscall.SIGINT)
	s := New(t.TempDir(), filepath.Join("..", ".."), io.Discard, io.Discard)
	stop := s.Watch()
	stop()
	if !signal.Ignored(syscall.SIGINT) {
		t.Fatal("SIGINT is not ignored after the stop of Watch")
	}
}
