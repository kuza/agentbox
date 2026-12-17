package main

import (
	"fmt"
	"io"

	"github.com/kuza/agentbox/internal/manifest/manifesttest"
)

// internalManifestCase runs a golden case of tests/manifest through the Go
// package manifest, for the bash runner of the cases
// (test_manifest_conformance, tests/run.sh):
//
//	agentbox internal manifest-case <dump|message> <schema dir> <case dir> <module dir> <config file>
//
// <module dir> has the module.toml of the case, as the runner makes it.
// <config file> is the settings file that the message of a missing Setting
// names. It writes the dump of tests/manifest/README (dump), or the
// message of the problem, which is empty at status 0 (message). Any exit
// status that is not 0 is a failure, with the reason on stderr.
func internalManifestCase(args []string, stdout, stderr io.Writer) int {
	if len(args) != 5 || (args[0] != "dump" && args[0] != "message") {
		fmt.Fprintf(stderr, "agentbox internal manifest-case: usage: manifest-case <dump|message> <schema dir> <case dir> <module dir> <config file>\n")
		return 2
	}
	res, err := manifesttest.Run(manifesttest.Case{SchemaDir: args[1], Dir: args[2], ModuleDir: args[3], ConfigFile: args[4]})
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal manifest-case: %v\n", err)
		return 1
	}
	out := res.Dump
	if args[0] == "message" {
		out = res.Message + "\n"
	}
	if _, err := io.WriteString(stdout, out); err != nil {
		fmt.Fprintf(stderr, "agentbox internal manifest-case: %v\n", err)
		return 1
	}
	return 0
}
