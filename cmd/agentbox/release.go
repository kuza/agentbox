package main

import (
	"fmt"
	"os"

	"github.com/kuza/agentbox/internal/release"
)

// runRelease runs "agentbox update [--yes]" and "agentbox rollback", and
// gives the exit status. As each command of an installed version, it
// first links the completion and writes the environment.d file, which an
// update by an older version did not make (lib/command.sh does the same
// for the commands of bash).
//
// On a system with no build, the launcher gives rollback to bash
// (release_rollback, lib/release.sh) with no binary.
func runRelease(args []string) int {
	_, root, err := paths()
	if err != nil {
		fmt.Fprintf(os.Stderr, "agentbox: error: %v\n", err)
		return 126
	}
	// The signals that the caller ignored stay ignored in the programs
	// that the command starts (curl, tar, ssh-keygen).
	ignoreInherited(os.Environ())
	e := release.NewEnv(root, os.Stdin, os.Stdout, os.Stderr)
	e.SyncAtStart()
	if args[0] == "rollback" {
		return e.Rollback()
	}
	return e.Update(args[1:])
}
