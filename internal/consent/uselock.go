package consent

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
)

// The use lock mcp.git.d/use.lock (mcp_git_use_hold of lib/mcp-git.sh,
// and the removals of package gitsource). Go and bash use the same
// protocol, so that they see each other:
//   - The file opens for append, and is made when it does not exist.
//   - A start holds flock(2) shared from the read of the links until the
//     agent config write ends. It waits for the lock.
//   - A version directory goes only under flock(2) exclusive, with no
//     wait. When a start holds the lock, the version stays.
//
// The bash start holds the lock shared in a helper process. A Go child of
// the bash start takes the lock shared too. This is safe: two shared
// locks do not block each other, and no process waits for the exclusive
// lock, so the child cannot wait for a lock that its parent holds.

// ErrBusy: another process holds the use lock (status 75 of the removed
// mcp_git_use_excl of bash).
var ErrBusy = errors.New("another agentbox process uses the modules from git")

// UseLock gives the path of the use lock.
func (s Store) UseLock() string { return filepath.Join(s.DataDir(), "use.lock") }

// Use is a shared hold of the use lock. A nil *Use holds nothing.
type Use struct {
	f *os.File
}

// HoldUse takes the use lock shared, and waits while another process
// holds it exclusive. When the directory mcp.git.d does not exist, no
// Module from git is installed: it takes nothing, and gives a nil *Use.
// The file has the flag close-on-exec. Thus a program that this process
// starts does not get the lock.
func (s Store) HoldUse() (*Use, error) {
	if info, err := os.Stat(s.DataDir()); err != nil || !info.IsDir() {
		return nil, nil
	}
	f, err := s.openUseLock()
	if err != nil {
		return nil, err
	}
	if err := flock(f, syscall.LOCK_SH); err != nil {
		f.Close()
		return nil, err
	}
	return &Use{f: f}, nil
}

// Release releases the hold. Nothing to do for a nil *Use.
func (u *Use) Release() error {
	if u == nil || u.f == nil {
		return nil
	}
	err := u.f.Close()
	u.f = nil
	return err
}

// WithUseExclusive runs fn with the use lock exclusive, when no other
// process holds the lock now. It does not wait: ErrBusy when another
// process holds it, and fn does not run. Else the error of fn. Do not
// call HoldUse in fn: it waits forever for this lock of its own process.
func (s Store) WithUseExclusive(fn func() error) error {
	f, err := s.openUseLock()
	if err != nil {
		return err
	}
	defer f.Close()
	if err := flock(f, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return ErrBusy
		}
		return err
	}
	return fn()
}

func (s Store) openUseLock() (*os.File, error) {
	return os.OpenFile(s.UseLock(), os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
}

// flock runs flock(2) again after a signal.
func flock(f *os.File, how int) error {
	for {
		err := syscall.Flock(int(f.Fd()), how)
		if !errors.Is(err, syscall.EINTR) {
			return err
		}
	}
}
