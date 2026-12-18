package gitsource

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kuza/agentbox/internal/consent"
)

// The tests of seam 1 (test_mcp_git_screen_golden_* in tests/run.sh) own
// the text of the screens. The tests here help the work on screen.go.

// A signal before the screen: no screen, and the write lock stays with
// the sync.
func TestScreenSignalBeforeScreen(t *testing.T) {
	s, errOut := pendingSetup(t, map[string]string{"module.toml": "format = 1\n"})
	if !s.takeLock() {
		t.Fatal("no lock")
	}
	defer s.unlock()
	s.sig.status = 143
	tree := strings.Repeat("a", 40)
	if _, ok := s.screen("jira", tree, "y/N/s", consent.Record{"URL": "https://git.test/jira"}, nil); ok {
		t.Fatal("screen ok after a signal")
	}
	if errOut.Len() != 0 {
		t.Errorf("output %q", errOut.String())
	}
	if s.lock == nil {
		t.Error("the write lock went before the screen")
	}
}

// The screen reads the view of the installed version under the write
// lock. Load cannot read a FIFO as module.toml (a special file makes the
// Module broken). Thus the schema of the manifest is a FIFO here: the read
// of the view waits for it. While the read waits, another open file of
// the lock must not get the lock. Then a signal stops the screen.
func TestScreenReadsInstalledUnderLock(t *testing.T) {
	s, errOut := pendingSetup(t, map[string]string{"module.toml": "format = 1\n"})
	tree := strings.Repeat("a", 40)
	vdir := s.versionDir("jira", tree)
	if err := os.MkdirAll(vdir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(vdir+"/module.toml", []byte("format = 1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	schema := filepath.Join(s.schemaDir(), "manifest.toml")
	if err := os.MkdirAll(s.schemaDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(schema, 0o600); err != nil {
		t.Fatal(err)
	}
	if !s.takeLock() {
		t.Fatal("no lock")
	}
	defer s.unlock()
	done := make(chan bool, 1)
	go func() {
		_, ok := s.screen("jira", tree, "y/N/s", consent.Record{"URL": "https://git.test/jira"}, nil)
		done <- ok
	}()
	// The open of the FIFO for a write fails (ENXIO) until the read opens
	// it.
	var w *os.File
	for i := 0; w == nil; i++ {
		if i == 1000 {
			t.Fatal("the screen did not read the view of the installed version")
		}
		f, err := os.OpenFile(schema, os.O_WRONLY|syscall.O_NONBLOCK, 0)
		if err != nil {
			time.Sleep(10 * time.Millisecond)
			continue
		}
		w = f
	}
	other, err := os.OpenFile(s.lockFile(), os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		t.Fatal(err)
	}
	if syscall.Flock(int(other.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) == nil {
		t.Error("the write lock is free while the screen reads the installed version")
	}
	other.Close()
	s.got(syscall.SIGTERM)
	w.Close()
	select {
	case ok := <-done:
		if ok {
			t.Error("screen ok after a signal")
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the screen did not end")
	}
	if errOut.Len() != 0 {
		t.Errorf("output %q", errOut.String())
	}
}

// withStdin runs f with the read end of a pipe as fd 0. The pipe has
// text, and then its end.
func withStdin(t *testing.T, text string, f func()) {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved, err := syscall.Dup(0)
	if err != nil {
		t.Fatal(err)
	}
	if err := syscall.Dup2(int(r.Fd()), 0); err != nil {
		t.Fatal(err)
	}
	defer func() {
		syscall.Dup2(saved, 0)
		syscall.Close(saved)
		r.Close()
	}()
	if _, err := w.WriteString(text); err != nil {
		t.Fatal(err)
	}
	w.Close()
	f()
}

// The reply is one line, with no NUL. The rest of a piped input stays for
// the next read, as with read -r of bash.
func TestReadReplyOneLine(t *testing.T) {
	s := New(t.TempDir(), t.TempDir(), nil, nil)
	withStdin(t, "y\x00es\nq\nlast", func() {
		for _, want := range []string{"yes", "q", "last", ""} {
			reply, stopped := s.readReply()
			if stopped || reply != want {
				t.Errorf("reply %q (stopped %v), want %q", reply, stopped, want)
			}
		}
	})
}

// bashQuote gives the text of printf %q of bash.
func TestBashQuote(t *testing.T) {
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("no bash")
	}
	texts := []string{
		"", "/home/u/.config/agentbox/mcp.git.d/pending/jira", "a b", "#a", "a#b", "~a", "a~", "a=~b", "a:~b",
		"[x]*?", "a'b\"c", "a\\b", "$HOME", "a!b&c;d|e<f>g(h)i{j}k,l^m`n", "%+-.,/:=@_",
		"é", "a é", "a\tb", "a\nb", "\x1b\x7f\a\b\f\r\v", "x\x01'\\y", "é\x01", "\xc2\x85", "~\x01", "a\xffb",
	}
	for _, loc := range []string{"C", "C.UTF-8"} {
		t.Setenv("LC_ALL", loc)
		for _, s := range texts {
			out, err := exec.Command(bash, "-c", `printf '%q' "$1"`, "-", s).Output()
			if err != nil {
				t.Fatal(err)
			}
			if got := bashQuote(s); got != string(out) {
				t.Errorf("LC_ALL=%s: bashQuote(%q) = %q, bash gives %q", loc, s, got, out)
			}
		}
	}
}
