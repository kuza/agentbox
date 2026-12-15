package main

import (
	"fmt"
	"io"
	"maps"
	"slices"
	"strings"

	"github.com/kuza/agentbox/internal/records"
)

// internalCommand is a command that the bash scripts call as
// "agentbox internal <name> <args>". It returns the exit status.
type internalCommand func(args []string, stdout, stderr io.Writer) int

var internalCommands = map[string]internalCommand{
	"echo": internalEcho,
}

// openHint helps a user who wants to open a repository named internal.
const openHint = "To open a directory with the name internal, give it as a path: agentbox ./internal\n"

// runInternal runs the internal command that args[0] names. A missing or
// unknown name is exit status 2, with the names on stderr.
func runInternal(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintf(stderr, "agentbox internal: no command; the commands are: %s."+
			" They are for the bash scripts of agentbox, not for users.\n%s", internalNames(), openHint)
		return 2
	}
	cmd, ok := internalCommands[args[0]]
	if !ok {
		fmt.Fprintf(stderr, "agentbox internal: unknown command '%s'; the commands are: %s\n%s",
			args[0], internalNames(), openHint)
		return 2
	}
	return cmd(args[1:], stdout, stderr)
}

func internalNames() string {
	return strings.Join(slices.Sorted(maps.Keys(internalCommands)), ", ")
}

// internalEcho writes each argument as one field of the record stream.
// The tests of the bash record reader (internal_records) use it.
func internalEcho(args []string, stdout, stderr io.Writer) int {
	w := records.NewWriter(stdout)
	for _, a := range args {
		if err := w.Record(a); err != nil {
			fmt.Fprintf(stderr, "agentbox internal echo: %v\n", err)
			return 1
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintf(stderr, "agentbox internal echo: %v\n", err)
		return 1
	}
	return 0
}
