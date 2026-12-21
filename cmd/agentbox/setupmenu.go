package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"syscall"

	"github.com/kuza/agentbox/internal/records"
	"github.com/kuza/agentbox/internal/setupmenu"
)

const setupMenuUsage = "agentbox internal setup-menu: usage: setup-menu show|act <schema dir> <home dir> <AB_EGRESS default>" +
	" <your skill sources dir> <shared skill sources dir> <your pi extensions dir> <shared pi extensions dir>" +
	" <your egress groups dir> <shared egress groups dir> <first number> [<number> [e|a]]\n"

// internalSetupMenu runs the sections of agentbox setup that are not about
// Modules (internal/setupmenu), for the bash menu (lib/setup.sh):
//
//	agentbox internal setup-menu show <places...> <first number>
//	agentbox internal setup-menu act <places...> <first number> <number> [e|a]
//
// The places are the arguments of setupmenu.Places, in the order of the
// usage text. "show" writes the lines of the sections. "act" acts on the
// entry <number>, and asks its questions on stdout. It reads the replies
// from stdin, one byte at a time, so that the rest of the input stays for
// bash.
//
// File descriptor 3 has the state of the bash menu: records of three
// fields, "file <key> <value>" (SETUP_FILE) and "new <key> <change>"
// (SETUP_NEW). After "act", file descriptor 4 gets one record of two fields
// for each key of the sections: the key and its change, or an empty
// change for no change. Exit 0: the records are complete. The variable
// AGENTBOX_SETUP_PARENT has the pid of the bash menu: when the menu ends,
// this process ends too.
func internalSetupMenu(args []string, stdout, stderr io.Writer) int {
	if !stopWithParent() {
		return 1
	}
	return setupMenu(args, os.NewFile(3, "state"), os.NewFile(4, "changes"), setupmenu.FDReader{FD: 0}, stdout, stderr)
}

func setupMenu(args []string, state io.Reader, changes io.Writer, in setupmenu.LineReader, stdout, stderr io.Writer) int {
	if len(args) < 11 || (args[0] == "show" && len(args) != 11) || (args[0] == "act" && len(args) != 12 && len(args) != 13) ||
		(args[0] != "show" && args[0] != "act") {
		fmt.Fprint(stderr, setupMenuUsage)
		return 2
	}
	first, err := strconv.Atoi(args[10])
	if err != nil || first < 1 {
		fmt.Fprint(stderr, setupMenuUsage)
		return 2
	}
	p := setupmenu.Places{
		SchemaDir: args[1], Home: args[2], EgressDefault: args[3],
		Skills: args[4:6], PiExtensions: args[6:8], Egress: args[8:10],
	}
	file, pending, err := readMenuState(state)
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal setup-menu: %v\n", err)
		return 1
	}
	m, err := setupmenu.New(p, first, file, pending)
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal setup-menu: %v\n", err)
		return 1
	}
	if args[0] == "show" {
		if err := setupmenu.WriteSections(stdout, m); err != nil {
			fmt.Fprintf(stderr, "agentbox internal setup-menu: %v\n", err)
			return 1
		}
		return 0
	}
	cmd := ""
	if len(args) == 13 {
		cmd = args[12]
	}
	if err := setupmenu.RunAct(m, args[11], cmd, in, stdout); err != nil {
		fmt.Fprintf(stderr, "agentbox internal setup-menu: %v\n", err)
		return 1
	}
	now := m.Pending()
	w := records.NewWriter(changes)
	for _, k := range setupmenu.Keys() {
		if err := w.Record(k, now[k]); err != nil {
			fmt.Fprintf(stderr, "agentbox internal setup-menu: %v\n", err)
			return 1
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintf(stderr, "agentbox internal setup-menu: %v\n", err)
		return 1
	}
	return 0
}

// parentEnv holds the pid of the bash menu, the parent of this process.
const parentEnv = "AGENTBOX_SETUP_PARENT"

// stopWithParent makes the kernel kill this process when its parent ends.
// Thus a question of Go does not stay and read the terminal after the
// bash menu stopped (for example after a SIGTERM to the menu only).
// SIGKILL: a signal that the process cannot ignore. The parent can end
// before the call: then the parent is not the pid of parentEnv, and the
// result is false.
func stopWithParent() bool {
	if _, _, errno := syscall.RawSyscall(syscall.SYS_PRCTL, syscall.PR_SET_PDEATHSIG, uintptr(syscall.SIGKILL), 0); errno != 0 {
		return false
	}
	want := os.Getenv(parentEnv)
	return want == "" || want == strconv.Itoa(os.Getppid())
}

// readMenuState reads the records "file|new <key> <value>".
func readMenuState(r io.Reader) (file, pending map[string]string, err error) {
	file, pending = map[string]string{}, map[string]string{}
	if r == nil {
		return file, pending, nil
	}
	data, err := io.ReadAll(r)
	if err != nil {
		return nil, nil, fmt.Errorf("cannot read the state of the menu: %w", err)
	}
	if len(data) == 0 {
		return file, pending, nil
	}
	if data[len(data)-1] != 0 {
		return nil, nil, errors.New("the state of the menu does not end with a NUL")
	}
	f := bytes.Split(data[:len(data)-1], []byte{0})
	if len(f)%3 != 0 {
		return nil, nil, errors.New("the state of the menu has a record that is not complete")
	}
	for i := 0; i < len(f); i += 3 {
		switch string(f[i]) {
		case "file":
			file[string(f[i+1])] = string(f[i+2])
		case "new":
			pending[string(f[i+1])] = string(f[i+2])
		default:
			return nil, nil, fmt.Errorf("the state of the menu has an unknown record type '%s'", f[i])
		}
	}
	return file, pending, nil
}
