package main

import (
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"
	"strings"

	"github.com/kuza/agentbox/internal/records"
	"github.com/kuza/agentbox/internal/toml"
)

// internalCommand is a command that the bash scripts call as
// "agentbox internal <name> <args>". It returns the exit status.
type internalCommand func(args []string, stdout, stderr io.Writer) int

var internalCommands = map[string]internalCommand{
	"binary":                internalBinary,
	"convert-old-files":     internalConvertOldFiles,
	"echo":                  internalEcho,
	"egress-conf":           internalEgressConf,
	"egress-hosts":          internalEgressHosts,
	"git-sync":              internalGitSync,
	"manifest-case":         internalManifestCase,
	"manifest-load":         internalManifestLoad,
	"module-index":          internalModuleIndex,
	"pi-extensions-sources": internalPiExtensionsSources,
	"settings-read":         internalSettingsRead,
	"setup-menu":            internalSetupMenu,
	"skills-sources":        internalSkillsSources,
	"toml-convert":          internalTOMLConvert,
	"toml-read":             internalTOMLRead,
	"toml-set":              internalTOMLSet,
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

// internalBinary writes the path of this binary and a newline. A bash
// script that the agentbox command did not start runs it through the
// launcher next to it (internal_binary, lib/internal.sh).
func internalBinary(args []string, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "agentbox internal binary: usage: binary (no arguments)\n")
		return 2
	}
	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal binary: %v\n", err)
		return 1
	}
	fmt.Fprintln(stdout, exe)
	return 0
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

// internalTOMLRead reads a TOML file with its schema, for toml_load
// (lib/toml.sh):
//
//	agentbox internal toml-read <schema file> <kind> <file>
//
// It writes records of five fields: the type (value or error), the key or
// the code of the error, the line, the end line, and the value for bash or
// the message. Exit 0: the records tell whether the file is good. A bad
// file gives error records only. Any other exit status is a failure of
// the reader, with the reason on stderr.
func internalTOMLRead(args []string, stdout, stderr io.Writer) int {
	if len(args) != 3 {
		fmt.Fprintf(stderr, "agentbox internal toml-read: usage: toml-read <schema file> <kind> <file>\n")
		return 2
	}
	recs, err := toml.Read(args[0], args[1], args[2])
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal toml-read: %v\n", err)
		return 1
	}
	w := records.NewWriter(stdout)
	for _, r := range recs {
		if err := w.Record(r.Fields()...); err != nil {
			fmt.Fprintf(stderr, "agentbox internal toml-read: %v\n", err)
			return 1
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintf(stderr, "agentbox internal toml-read: %v\n", err)
		return 1
	}
	return 0
}

// internalTOMLConvert converts an old file of agentbox v0.1.x to TOML, for
// uninstall_config (lib/uninstall.sh). The conversion of a start runs in
// internal/oldfiles (convert-old-files).
//
//	agentbox internal toml-convert <schema file> <form> <old file>
//
// The form is hosts, keys or source (toml.ConvertOld). It writes the TOML
// file to stdout, and "<old file>:<line>: <message>" lines to stderr.
// Exit 0: the conversion worked, and the lines on stderr are warnings.
// Exit 4: the old file has errors, and stdout is empty. Any other exit
// status is a failure of the writer.
func internalTOMLConvert(args []string, stdout, stderr io.Writer) int {
	if len(args) != 3 {
		fmt.Fprintf(stderr, "agentbox internal toml-convert: usage: toml-convert <schema file> <form> <old file>\n")
		return 2
	}
	c, err := toml.ConvertOld(args[0], args[1], args[2])
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal toml-convert: %v\n", err)
		return 1
	}
	for _, m := range c.Messages {
		fmt.Fprintln(stderr, m)
	}
	if c.Failed {
		return 4
	}
	if _, err := stdout.Write(c.Out); err != nil {
		fmt.Fprintf(stderr, "agentbox internal toml-convert: %v\n", err)
		return 1
	}
	return 0
}

// internalTOMLSet changes one key of a flat settings file, line by line,
// for config_set (lib/config.sh):
//
//	agentbox internal toml-set <schema file> <file> <name> <list keys> <true keys> <key> [<value>]
//
// <name> is the name of the file in messages. <list keys> are the keys of
// the modules that take a list. <true keys> are the bool keys that are
// true when not set. Spaces separate the keys of each list (toml.Edit). Without
// <value>, it unsets the key. It writes the changed file to stdout, and
// does not change <file>. Exit 0: stdout has the file. Exit 3: there is
// nothing to change, and stdout is empty. Exit 4: the change is refused,
// with the reason on stderr. Any other exit status is a failure.
func internalTOMLSet(args []string, stdout, stderr io.Writer) int {
	if len(args) != 6 && len(args) != 7 {
		fmt.Fprintf(stderr, "agentbox internal toml-set: usage: toml-set <schema file> <file> <name> <list keys> <true keys> <key> [<value>]\n")
		return 2
	}
	e := toml.Edit{
		Name:          args[2],
		Lists:         strings.Fields(args[3]),
		TrueWhenUnset: strings.Fields(args[4]),
		Key:           args[5],
		Unset:         len(args) == 6,
	}
	if !e.Unset {
		e.Value = args[6]
	}
	out, changed, err := toml.SetLine(args[0], args[1], e)
	var refused *toml.Refused
	switch {
	case errors.As(err, &refused):
		fmt.Fprintln(stderr, refused.Message)
		return 4
	case err != nil:
		fmt.Fprintf(stderr, "agentbox internal toml-set: %v\n", err)
		return 1
	case !changed:
		return 3
	}
	if _, err := stdout.Write(out); err != nil {
		fmt.Fprintf(stderr, "agentbox internal toml-set: %v\n", err)
		return 1
	}
	return 0
}
