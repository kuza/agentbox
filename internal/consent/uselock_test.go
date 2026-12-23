package consent

import (
	"bufio"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// deadline is the longest wait for a lock call that must not wait.
const deadline = 5 * time.Second

// within runs f, and fails the test when f does not end before the
// deadline. Thus a wrong lock mode fails fast and does not hang.
func within(t *testing.T, what string, f func()) {
	t.Helper()
	done := make(chan struct{})
	go func() {
		defer close(done)
		f()
	}()
	select {
	case <-done:
	case <-time.After(deadline):
		t.Fatalf("%s did not end in %v", what, deadline)
	}
}

func needFlock(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath("flock"); err != nil {
		t.Skip("no flock command")
	}
}

// bashHold holds the use lock with the flock command, as
// mcp_git_use_hold (mode -s) does. It returns when the lock is held. The
// cleanup of the test ends the hold. The hold ends also after 30 s, so a
// test binary that stops before its cleanup leaves no process.
func bashHold(t *testing.T, s Store, mode string) {
	t.Helper()
	needFlock(t)
	dir := t.TempDir()
	held, release := filepath.Join(dir, "held"), filepath.Join(dir, "release")
	cmd := exec.Command("bash", "-c", `exec 9>> "$1" && flock "$2" 9 && touch "$3" && for i in $(seq 600); do [ -e "$4" ] && break; sleep 0.05; done`,
		"bash", s.UseLock(), mode, held, release)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		os.WriteFile(release, nil, 0o644)
		cmd.Wait()
	})
	for end := time.Now().Add(deadline); time.Now().Before(end); time.Sleep(25 * time.Millisecond) {
		if _, err := os.Stat(held); err == nil {
			return
		}
	}
	t.Fatal("the flock command did not take the lock")
}

// bashFree is true when "flock -n -x" of bash (the protocol of the removed
// mcp_git_use_excl) gets the lock now.
func bashFree(t *testing.T, s Store) bool {
	t.Helper()
	return exec.Command("flock", "-n", "-x", s.UseLock(), "true").Run() == nil
}

func store(t *testing.T) Store {
	t.Helper()
	s := Store{Home: t.TempDir()}
	if err := os.MkdirAll(s.DataDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	return s
}

func hold(t *testing.T, s Store) *Use {
	t.Helper()
	var u *Use
	var err error
	within(t, "HoldUse", func() { u, err = s.HoldUse() })
	if err != nil || u == nil {
		t.Fatalf("HoldUse: %v, %v", u, err)
	}
	return u
}

func exclusive(t *testing.T, s Store) (ran bool, err error) {
	t.Helper()
	within(t, "WithUseExclusive", func() {
		err = s.WithUseExclusive(func() error { ran = true; return nil })
	})
	return ran, err
}

// A Go child of the bash start takes the lock shared next to the shared
// lock of bash, with no wait. Then a remove (exclusive, no wait) gets
// ErrBusy, also after bash releases: the hold of Go counts.
func TestGoChildHoldsNextToTheBashStart(t *testing.T) {
	s := store(t)
	bashHold(t, s, "-s")
	u := hold(t, s)
	if ran, err := exclusive(t, s); !errors.Is(err, ErrBusy) || ran {
		t.Fatalf("WithUseExclusive: %v, ran %v; want ErrBusy", err, ran)
	}
	if err := u.Release(); err != nil {
		t.Fatal(err)
	}
	if ran, err := exclusive(t, s); !errors.Is(err, ErrBusy) || ran {
		t.Fatalf("WithUseExclusive while bash holds: %v, ran %v; want ErrBusy", err, ran)
	}
}

// A hold of Go blocks an exclusive flock of another process. After the
// release, bash and Go get the lock exclusive.
func TestBashSeesTheHoldOfGo(t *testing.T) {
	needFlock(t)
	s := store(t)
	u := hold(t, s)
	if bashFree(t, s) {
		t.Error("flock -n -x got the lock while Go held it")
	}
	if err := u.Release(); err != nil {
		t.Fatal(err)
	}
	if !bashFree(t, s) {
		t.Error("flock -n -x did not get the lock after the release")
	}
	if ran, err := exclusive(t, s); err != nil || !ran {
		t.Errorf("WithUseExclusive: %v, ran %v", err, ran)
	}
}

// HoldUse waits while another process holds the lock exclusive.
func TestHoldWaitsForExclusive(t *testing.T) {
	s := store(t)
	l, err := os.OpenFile(s.UseLock(), os.O_WRONLY|os.O_CREATE, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	if err := syscall.Flock(int(l.Fd()), syscall.LOCK_EX); err != nil {
		t.Fatal(err)
	}
	done := make(chan *Use, 1)
	go func() {
		u, err := s.HoldUse()
		if err != nil {
			t.Error(err)
		}
		done <- u
	}()
	select {
	case <-done:
		t.Fatal("HoldUse did not wait for the exclusive lock")
	case <-time.After(300 * time.Millisecond):
	}
	if err := syscall.Flock(int(l.Fd()), syscall.LOCK_UN); err != nil {
		t.Fatal(err)
	}
	select {
	case u := <-done:
		if u == nil {
			t.Fatal("no hold after the release")
		}
		u.Release()
	case <-time.After(deadline):
		t.Fatal("HoldUse did not get the lock after the release")
	}
}

// A program that the holder starts does not get the lock file: the file
// has the flag close-on-exec. Thus a child that stays (conmon) keeps no
// lock.
func TestChildGetsNoLock(t *testing.T) {
	s := store(t)
	u := hold(t, s)
	defer u.Release()
	out, err := exec.Command("sh", "-c", `for f in /proc/$$/fd/*; do readlink "$f"; done`).Output()
	if err != nil {
		t.Skip("no /proc: ", err)
	}
	if strings.Contains(string(out), s.UseLock()) {
		t.Errorf("the child has the lock file open:\n%s", out)
	}
}

// With no mcp.git.d, no Module from git is installed: HoldUse takes
// nothing and makes no file.
func TestHoldWithNoData(t *testing.T) {
	s := Store{Home: t.TempDir()}
	u, err := s.HoldUse()
	if err != nil || u != nil {
		t.Fatalf("HoldUse: %v, %v", u, err)
	}
	if _, err := os.Stat(s.DataDir()); !os.IsNotExist(err) {
		t.Errorf("HoldUse made %s", s.DataDir())
	}
	if err := u.Release(); err != nil {
		t.Error(err)
	}
}

// The lock of bash is the lock of Go: while the real mcp_git_use_hold of
// lib/mcp-git.sh holds it, WithUseExclusive gets ErrBusy. After
// mcp_git_use_release, it gets the lock. (Before ticket 20, this test ran
// the removed mcp_git_use_excl of bash while Go held the lock.)
func TestGoRemoveSeesTheHoldOfBash(t *testing.T) {
	needFlock(t)
	lib, err := filepath.Abs(filepath.Join("..", "..", "lib", "mcp-git.sh"))
	if err != nil {
		t.Fatal(err)
	}
	s := store(t)
	cmd := exec.Command("bash", "-c", `source "$1"; USER_MCP_GIT_DATA="$2/mcp.git.d"
mcp_git_use_hold; echo held; read -r _; mcp_git_use_release; echo released; read -r _`, "bash", lib, s.Home)
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer cmd.Wait()
	defer in.Close()
	lines := bufio.NewReader(out)
	wait := func(want string) {
		t.Helper()
		within(t, "bash "+want, func() {
			line, _ := lines.ReadString('\n')
			if line != want+"\n" {
				t.Errorf("bash: %q, want %q", line, want)
			}
		})
	}
	ran := false
	wait("held")
	if err := s.WithUseExclusive(func() error { ran = true; return nil }); !errors.Is(err, ErrBusy) || ran {
		t.Errorf("WithUseExclusive while bash holds the lock: %v (ran %v), want ErrBusy", err, ran)
	}
	in.Write([]byte("\n"))
	wait("released")
	if err := s.WithUseExclusive(func() error { ran = true; return nil }); err != nil || !ran {
		t.Errorf("WithUseExclusive after the release: %v (ran %v)", err, ran)
	}
	in.Write([]byte("\n"))
}
