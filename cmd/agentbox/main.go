// Command agentbox is the entry point of agentbox. The shell launcher (the
// file agentbox at the top of a release or a clone) starts it.
//
// "agentbox update" and "agentbox rollback" run in Go (release.go), and
// "agentbox sync-skills" and "agentbox sync-pi-extension" too (sources.go),
// and "agentbox setup" (setup.go) and "agentbox uninstall" (uninstall.go).
// The binary gives each other command to the bash scripts: it replaces
// itself with "bash lib/command.sh <arguments>" (execve). Thus bash gets
// the same process, the arguments, the environment, the open files
// (stdin, stdout, stderr) and the signals. The exit status of bash is the
// exit status of the command. Bash gets the path of the binary in
// AGENTBOX_BINARY, for "agentbox internal" (lib/internal.sh).
//
// "agentbox internal <command>" runs the commands that the bash scripts
// call (internal.go). It is not a command for users.
package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
)

// sigIgnEnv holds the signals that the process ignored when the launcher
// started it: the SigIgn mask of /proc/<pid>/status, in hex. The Go
// runtime catches most signals, also an ignored one, and execve sets a
// caught signal back to its default action. Thus the binary ignores these
// signals again before execve, and bash gets them ignored, as before.
const sigIgnEnv = "AGENTBOX_LAUNCHER_SIGIGN"

// rootEnv holds the directory of the launcher, with lib/command.sh. The
// binary of a clone is outside the clone (the launcher, build.sh). With no
// launcher, the root is the parent of the directory of the binary.
const rootEnv = "AGENTBOX_LAUNCHER_ROOT"

// binaryEnv gives the path of this binary to bash.
const binaryEnv = "AGENTBOX_BINARY"

func main() {
	args := os.Args[1:]
	if len(args) > 0 {
		switch args[0] {
		case "internal":
			os.Exit(runInternal(args[1:], os.Stdout, os.Stderr))
		case "update", "rollback":
			os.Exit(runRelease(args))
		case "sync-skills", "sync-pi-extension":
			os.Exit(runSync(args))
		case "setup":
			os.Exit(runSetup())
		case "uninstall":
			os.Exit(runUninstall(args[1:]))
		}
	}
	status, err := delegate(args)
	fmt.Fprintf(os.Stderr, "agentbox: error: %v\n", err)
	os.Exit(status)
}

// delegate replaces the process with bash and lib/command.sh. It returns
// only on an error, with the exit status for it: 127 when there is no
// bash, as from "env bash", else 126.
func delegate(args []string) (int, error) {
	exe, root, err := paths()
	if err != nil {
		return 126, err
	}
	script := filepath.Join(root, "lib", "command.sh")
	if _, err := os.Stat(script); err != nil {
		return 126, fmt.Errorf("cannot find the bash scripts of agentbox: %w", err)
	}
	// The launcher of today found bash through PATH ("env bash"), also
	// in a relative PATH entry. Thus ErrDot is no error here.
	bash, err := exec.LookPath("bash")
	if err != nil && !errors.Is(err, exec.ErrDot) {
		return 127, fmt.Errorf("cannot find bash in PATH: %w", err)
	}
	env := os.Environ()
	ignoreInherited(env)
	env = withoutVars(env, sigIgnEnv, rootEnv, binaryEnv)
	env = append(env, binaryEnv+"="+exe)
	argv := append([]string{"bash", script}, args...)
	err = syscall.Exec(bash, argv, env)
	return 126, fmt.Errorf("cannot start %s: %w", bash, err)
}

// paths gives the path of this binary and the directory of the bash
// scripts of agentbox.
func paths() (exe, root string, err error) {
	exe, err = os.Executable()
	if err != nil {
		return "", "", fmt.Errorf("cannot find the path of the agentbox binary: %w", err)
	}
	// On Linux, the path has no links: it comes from /proc/self/exe.
	root, ok := os.LookupEnv(rootEnv)
	if !ok {
		// A release: <root>/bin/agentbox-<os>-<arch>.
		root = filepath.Dir(filepath.Dir(exe))
	}
	return exe, root, nil
}

// ignoreInherited ignores each signal of the mask in sigIgnEnv. A bad
// value changes nothing.
func ignoreInherited(env []string) {
	value, ok := lookupVar(env, sigIgnEnv)
	if !ok {
		return
	}
	mask, err := strconv.ParseUint(value, 16, 64)
	if err != nil {
		return
	}
	for bit := range 64 {
		if mask&(1<<bit) == 0 {
			continue
		}
		sig := syscall.Signal(bit + 1)
		if sig == syscall.SIGKILL || sig == syscall.SIGSTOP {
			continue
		}
		signal.Ignore(sig)
	}
}

func lookupVar(env []string, name string) (string, bool) {
	for _, kv := range env {
		if v, ok := strings.CutPrefix(kv, name+"="); ok {
			return v, true
		}
	}
	return "", false
}

// withoutVars removes the variables names from env, in place.
func withoutVars(env []string, names ...string) []string {
	return slices.DeleteFunc(env, func(kv string) bool {
		name, _, _ := strings.Cut(kv, "=")
		return slices.Contains(names, name)
	})
}
