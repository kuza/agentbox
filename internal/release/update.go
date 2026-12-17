package release

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"
)

// Update installs the latest release, after it shows the changes, and
// gives the exit status. With --yes as the first argument, it asks no
// question. Without --yes, it asks only at a terminal; with no terminal,
// it installs nothing.
func (e *Env) Update(args []string) int {
	yes := len(args) > 0 && args[0] == "--yes"
	if !e.Installed() {
		return e.errorf(2, "this agentbox is a clone (%s), not an installed version; update it with git pull", e.Root)
	}
	current := Version(e.Root)
	latest, ok := e.latest()
	if !ok {
		return e.errorf(1, "could not find the latest release of %s", e.Repo)
	}
	tag := latest.Tag
	if !Newer(tag, current) {
		fmt.Fprintf(e.Stdout, "agentbox: %s is the latest release\n", current)
		return 0
	}
	tmp, err := os.MkdirTemp("", "agentbox-update.")
	if err != nil {
		return e.errorf(1, "cannot make a temporary directory: %v", err)
	}
	stop := e.kids.RemoveOnSignal(tmp)
	defer stop()
	defer os.RemoveAll(tmp)

	tarball := filepath.Join(tmp, "release.tar.gz")
	sig := tarball + ".sig"
	if !e.download(latest.TarURL, tarball, "120") || !e.download(latest.SigURL, sig, "30") {
		return e.errorf(1, "download of %s failed", tag)
	}
	signers := filepath.Join(e.Root, "release", "allowed_signers")
	if !e.verify(tarball, sig, signers) {
		return e.errorf(1, "the signature of %s does not verify against %s; not installed."+
			" Report it: the release or the download may have been tampered with.", tag, signers)
	}
	x := filepath.Join(tmp, "x")
	if err := os.Mkdir(x, 0o700); err != nil {
		return e.errorf(1, "%v", err)
	}
	untar := e.kids.Command("tar", "-xzf", tarball, "-C", x)
	untar.Stdout = e.Stdout
	untar.Stderr = e.Stderr
	if err := e.kids.Run(untar); err != nil {
		// The exit status of tar, as with set -e of the bash code.
		status := 1
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() > 0 {
			status = exit.ExitCode()
		}
		return e.errorf(status, "cannot unpack the archive of %s", tag)
	}
	tree := filepath.Join(x, "agentbox-"+tag)
	if Version(tree) != tag {
		return e.errorf(1, "the archive of %s does not contain agentbox-%s/ with that version", tag, tag)
	}
	fmt.Fprintf(e.Stdout, "agentbox: %s -> %s (signature verified)\n", current, tag)
	changelog, _ := os.ReadFile(filepath.Join(tree, "CHANGELOG.md"))
	for _, line := range lines(NotesSince(string(changelog), current, tag)) {
		fmt.Fprintf(e.Stdout, "  %s\n", line)
	}
	if !yes && !e.confirm(fmt.Sprintf("agentbox: install %s? [y/N] ", tag)) {
		fmt.Fprintln(e.Stdout, "agentbox: not installed")
		return 0
	}
	if err := e.Place(tree, tag); err != nil {
		return e.errorf(1, "cannot install %s: %v", tag, err)
	}
	if err := e.Switch(tag); err != nil {
		return e.errorf(1, "cannot switch to %s: %v", tag, err)
	}
	return 0
}

// confirm asks the question at a terminal, and tells whether the answer
// starts with y or Y. With no terminal on stdin, the answer is no.
func (e *Env) confirm(question string) bool {
	if e.Stdin == nil || !isTerminal(e.Stdin.Fd()) {
		return false
	}
	fmt.Fprint(e.Stderr, question)
	var line strings.Builder
	b := make([]byte, 1)
	for {
		n, err := e.Stdin.Read(b)
		if n == 1 && b[0] == '\n' {
			break
		}
		if n == 1 {
			line.WriteByte(b[0])
		}
		if err != nil {
			// A line with no newline at its end is no answer, as for
			// "read" of bash.
			return false
		}
	}
	// read of bash removes the blanks at the start.
	reply := strings.TrimLeft(line.String(), " \t")
	return strings.HasPrefix(reply, "y") || strings.HasPrefix(reply, "Y")
}

// isTerminal tells whether the file descriptor is a terminal.
func isTerminal(fd uintptr) bool {
	var t syscall.Termios
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, syscall.TCGETS, uintptr(unsafe.Pointer(&t)))
	return errno == 0
}
