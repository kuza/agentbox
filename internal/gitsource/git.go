package gitsource

import (
	"bytes"
	"errors"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"github.com/kuza/agentbox/internal/stopsignal"
)

// GitTimeout is the longest time of one git call. A clone that takes
// longer is a network failure.
var GitTimeout = 120 * time.Second

// gitWaitDelay is the time that git() waits for the pipes after git ends.
var gitWaitDelay = 5 * time.Second

// signals holds the signal that the sync got, and the program that runs
// now. A signal sets the status (130 SIGINT, 143 SIGTERM, 129 SIGHUP) and
// goes to that program. The sync then stops where it can, as the traps of
// the bash sync did.
type signals struct {
	mu     sync.Mutex
	status int
	pid    int
	group  bool // pid is a process group: it gets SIGTERM
}

// Watch starts the signal handler of the sync. The function that it
// gives stops it. SIGTERM and SIGHUP stay ignored when the process got
// them ignored (stopsignal). SIGINT does not: bash starts the sync as a
// job in the background, and such a job gets SIGINT ignored. The item "a"
// of agentbox setup stops on SIGINT too, as when bash started the sync.
// After the stop, an ignored SIGINT is ignored again.
func (s *Sync) Watch() func() {
	ch := make(chan os.Signal, 1)
	done := make(chan struct{})
	intIgnored := signal.Ignored(syscall.SIGINT)
	signal.Notify(ch, syscall.SIGINT)
	stopsignal.Notify(ch, syscall.SIGTERM, syscall.SIGHUP)
	go func() {
		for {
			select {
			case sig := <-ch:
				s.got(sig.(syscall.Signal))
			case <-done:
				return
			}
		}
	}()
	return func() {
		signal.Stop(ch)
		close(done)
		if intIgnored {
			signal.Ignore(syscall.SIGINT)
		}
	}
}

func (s *Sync) got(sig syscall.Signal) {
	s.sig.mu.Lock()
	defer s.sig.mu.Unlock()
	// Only the first signal counts. mcp_git_go sends its signal again
	// until the sync ends, and the program got the first one.
	if s.sig.status != 0 {
		return
	}
	s.sig.status = 128 + int(sig)
	switch {
	case s.sig.pid == 0:
	case s.sig.group:
		if syscall.Kill(-s.sig.pid, syscall.SIGTERM) != nil {
			_ = syscall.Kill(s.sig.pid, syscall.SIGTERM)
		}
	default:
		_ = syscall.Kill(s.sig.pid, sig)
	}
}

// Signal gives the status of the signal that the sync got, or 0.
func (s *Sync) Signal() int {
	s.sig.mu.Lock()
	defer s.sig.mu.Unlock()
	return s.sig.status
}

func (s *Sync) stopped() bool { return s.Signal() != 0 }

// errStopped: a signal came before the program started.
var errStopped = errors.New("stopped by a signal")

// start starts cmd as the program that gets the signals. With group, cmd
// runs in a new session, and a signal sends SIGTERM to its process group.
func (s *Sync) start(cmd *exec.Cmd, group bool) error {
	s.sig.mu.Lock()
	defer s.sig.mu.Unlock()
	if s.sig.status != 0 {
		return errStopped
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	s.sig.pid = cmd.Process.Pid
	s.sig.group = group
	return nil
}

// ended clears the program that gets the signals.
func (s *Sync) ended() {
	s.sig.mu.Lock()
	s.sig.pid = 0
	s.sig.mu.Unlock()
}

// errTimeout: git took longer than GitTimeout.
var errTimeout = errors.New("git took too long")

// gitResult is the result of a git call.
type gitResult struct {
	out []byte
	err error // nil, errTimeout, errStopped or the error of exec
}

// gitEnvDrop are the variables that name a repository, and the askpass
// programs: git for the Modules from git runs with none of them.
var gitEnvDrop = []string{"GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
	"GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE",
	"GIT_REPLACE_REF_BASE", "GIT_QUARANTINE_PATH", "GIT_PREFIX", "GIT_ASKPASS", "SSH_ASKPASS"}

// gitEnv gives the environment of git.
func gitEnv() []string {
	var env []string
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		drop := false
		for _, d := range append(gitEnvDrop, "GIT_TERMINAL_PROMPT", "GIT_LFS_SKIP_SMUDGE", "GIT_NO_REPLACE_OBJECTS", "SSH_ASKPASS_REQUIRE") {
			if name == d {
				drop = true
			}
		}
		if !drop {
			env = append(env, kv)
		}
	}
	return append(env, "GIT_TERMINAL_PROMPT=0", "GIT_LFS_SKIP_SMUDGE=1", "GIT_NO_REPLACE_OBJECTS=1", "SSH_ASKPASS_REQUIRE=never")
}

// git runs git for the Modules from git (mcp_git_cmd of the bash code):
//   - in /, with --git-dir=<gitDir> (a bare repository of agentbox in
//     tmp/) or with no repository, and with no variable that names a
//     repository. Thus the .git/config and the hooks of the repository of
//     the user do not apply. --git-dir, not -C: git then does not look
//     for a repository in the parent directories.
//   - with no hooks, no fsmonitor, no submodules, no LFS and no replace
//     objects, and with the check of the objects (fsckObjects).
//   - in a new session, with no controlling terminal, and with the
//     standard input from /dev/null or <input>. With no askpass program.
//     Thus ssh and git cannot ask for a passphrase, a password or a new
//     host key: they fail at once. A credential helper of the user still
//     works.
//   - with a timeout (GitTimeout): then SIGTERM goes to the whole process
//     group of git, also ssh, and SIGKILL 5 seconds later.
//
// The lock files of the sync have the flag close-on-exec: a process that
// git leaves (an ssh master connection) does not keep a lock. A signal
// stops the process group of git, and git waits for it. stderr is the
// standard error of git: nil drops it.
func (s *Sync) git(input []byte, gitDir string, stderr io.Writer, args ...string) gitResult {
	return s.gitRun(input, gitDir, stderr, true, args)
}

// gitRun is git. With out false, the standard output of git goes to
// /dev/null, and no pipe stays open after git.
func (s *Sync) gitRun(input []byte, gitDir string, stderr io.Writer, out bool, args []string) gitResult {
	full := []string{}
	if gitDir != "" {
		full = append(full, "--git-dir="+gitDir)
	}
	full = append(full, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.askPass=",
		"-c", "transfer.fsckObjects=true", "-c", "fetch.fsckObjects=true",
		"-c", "submodule.recurse=false", "-c", "fetch.recurseSubmodules=false")
	full = append(full, args...)
	cmd := exec.Command("git", full...)
	cmd.Dir = "/"
	cmd.Env = gitEnv()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if input != nil {
		cmd.Stdin = bytes.NewReader(input)
	}
	var buf bytes.Buffer
	if out {
		cmd.Stdout = &buf
	}
	cmd.Stderr = stderr
	// A process that git leaves can keep the pipes open: Wait stops
	// gitWaitDelay after git ends.
	cmd.WaitDelay = gitWaitDelay
	if err := s.start(cmd, true); err != nil {
		return gitResult{err: err}
	}
	defer s.ended()
	timedOut := false
	var tmu sync.Mutex
	pid := cmd.Process.Pid
	done := make(chan struct{})
	kill := time.AfterFunc(GitTimeout, func() {
		tmu.Lock()
		timedOut = true
		tmu.Unlock()
		_ = syscall.Kill(-pid, syscall.SIGTERM)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			_ = syscall.Kill(-pid, syscall.SIGKILL)
		}
	})
	err := cmd.Wait()
	// The pipes stayed open, but git itself ended with status 0.
	if errors.Is(err, exec.ErrWaitDelay) && cmd.ProcessState != nil && cmd.ProcessState.Success() {
		err = nil
	}
	close(done)
	kill.Stop()
	tmu.Lock()
	defer tmu.Unlock()
	switch {
	case s.stopped():
		return gitResult{out: buf.Bytes(), err: errStopped}
	case timedOut:
		return gitResult{out: buf.Bytes(), err: errTimeout}
	}
	return gitResult{out: buf.Bytes(), err: err}
}

// line gives the output of a git call with no new line at its end, as
// $(...) of bash. ok is false after a failure.
func (r gitResult) line() (string, bool) {
	if r.err != nil {
		return "", false
	}
	return strings.TrimRight(string(r.out), "\n"), true
}

// accessible is true when this process can read and enter the directory
// ([[ -r && -x ]] of bash).
func accessible(dir string) bool {
	return syscall.Access(dir, 4|1) == nil
}

// isTerminal is true when the file descriptor is a terminal ([[ -t ]] of
// bash).
func isTerminal(fd uintptr) bool {
	var t syscall.Termios
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, syscall.TCGETS, uintptr(unsafe.Pointer(&t)))
	return errno == 0
}
