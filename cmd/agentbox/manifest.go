package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/manifest/index"
	"github.com/kuza/agentbox/internal/manifest/manifesttest"
	"github.com/kuza/agentbox/internal/records"
	"github.com/kuza/agentbox/internal/sources"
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

// parseOrigin gives the Origin of a Module kind of mcp_kind (lib/mcp.sh).
func parseOrigin(kind string) (manifest.Origin, bool) {
	switch kind {
	case "shared":
		return manifest.Shared, true
	case "local":
		return manifest.Local, true
	case "git":
		return manifest.Git, true
	}
	return 0, false
}

// loadModule runs manifest.Load for the Module in dir.
func loadModule(schemaDir, name, kind, dir string) (*manifest.Module, error) {
	origin, ok := parseOrigin(kind)
	if !ok {
		return nil, fmt.Errorf("unknown kind '%s': use shared, local or git", kind)
	}
	return manifest.Load(os.DirFS(dir), manifest.Source{Name: name, Origin: origin, Dir: dir, SchemaDir: schemaDir})
}

// internalManifestLoad reads a Module, for mcp_load (lib/mcp.sh):
//
//	agentbox internal manifest-load <config file> <declared|view> <schema dir> <name> <shared|local|git> <dir>
//
// <dir> is the directory of the Module. <config file> is the settings file
// that the message of a missing Setting names. With view, the standard
// input has the values of the Settings that bash has: the full name, the
// value and the place, each with a NUL at its end. A value of a reserved
// name goes away (manifest.Module.Reserved). It writes the records of
// manifest.Module.Records, each with manifest.RecordFields fields. Exit 0:
// the status record tells the result. Another exit status is a failure of
// the reader, with the reason on stderr.
func internalManifestLoad(args []string, stdout, stderr io.Writer) int {
	return manifestLoad(args, os.Stdin, stdout, stderr)
}

func manifestLoad(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) != 6 || (args[1] != "declared" && args[1] != "view") {
		fmt.Fprintf(stderr, "agentbox internal manifest-load: usage: manifest-load <config file> <declared|view> <schema dir> <name> <shared|local|git> <dir>\n")
		return 2
	}
	m, err := loadModule(args[2], args[3], args[4], args[5])
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal manifest-load: %v\n", err)
		return 1
	}
	var view *manifest.View
	if args[1] == "view" {
		in, err := io.ReadAll(stdin)
		if err != nil {
			fmt.Fprintf(stderr, "agentbox internal manifest-load: %v\n", err)
			return 1
		}
		s, err := settingValues(in, m)
		if err != nil {
			fmt.Fprintf(stderr, "agentbox internal manifest-load: %v\n", err)
			return 1
		}
		e := manifest.New(manifest.Deps{Host: manifest.OSHost{}})
		v := e.View(context.Background(), m, s, hostPlaces(args[0]))
		view = &v
	}
	w := records.NewWriter(stdout)
	for _, r := range m.Records(view) {
		if err := w.Record(r...); err != nil {
			fmt.Fprintf(stderr, "agentbox internal manifest-load: %v\n", err)
			return 1
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintf(stderr, "agentbox internal manifest-load: %v\n", err)
		return 1
	}
	return 0
}

// hostPlaces gives the places on this host for a View. configFile is the
// settings file that the message of a missing Setting names.
func hostPlaces(configFile string) manifest.Where {
	return manifest.Where{ConfigFile: configFile, Home: sources.Home(), Path: filepath.SplitList(os.Getenv("PATH"))}
}

// settingValues reads "<key>\0<value>\0<place>\0" triples. An empty value
// and a reserved name give no value.
func settingValues(in []byte, m *manifest.Module) (manifest.Settings, error) {
	s := manifest.Settings{}
	if len(in) == 0 {
		return s, nil
	}
	if in[len(in)-1] != 0 {
		return nil, errors.New("the input does not end with a NUL")
	}
	fields := strings.Split(string(in[:len(in)-1]), "\x00")
	if len(fields)%3 != 0 {
		return nil, errors.New("the input does not have three fields for each value")
	}
	for i := 0; i < len(fields); i += 3 {
		if fields[i+1] == "" || m.Reserved(fields[i]) {
			continue
		}
		s[fields[i]] = manifest.Value{Text: fields[i+1], Place: fields[i+2]}
	}
	return s, nil
}

// internalModuleIndex writes module.index (internal/manifest/index), for
// lib/mcp.sh:
//
//	agentbox internal module-index print <schema dir> <name> <shared|local|git> <dir>
//	agentbox internal module-index save <file> <lock file> <schema dir> <name> <shared|local|git> <dir>
//	agentbox internal module-index add <file> <lock file> <for_each name>...
//
// print writes the index of the Module in <dir> with no for_each names to
// stdout (mcp_index_tree). save writes the cache index <file> of the
// Module when it changed, and keeps the for_each names of the file. add
// adds the for_each names to the cache index <file>. Exit 1: the Module
// has a problem or the command cannot write the file. save and add then
// write no message: the caller warns.
func internalModuleIndex(args []string, stdout, stderr io.Writer) int {
	const usage = "agentbox internal module-index: usage: module-index print <schema dir> <name> <kind> <dir>" +
		" | save <file> <lock file> <schema dir> <name> <kind> <dir> | add <file> <lock file> <for_each name>...\n"
	if len(args) == 0 {
		fmt.Fprint(stderr, usage)
		return 2
	}
	switch {
	case args[0] == "print" && len(args) == 5:
		m, err := loadModule(args[1], args[2], args[3], args[4])
		if err != nil {
			fmt.Fprintf(stderr, "agentbox internal module-index: %v\n", err)
			return 1
		}
		if ps := m.Problems(); len(ps) > 0 {
			fmt.Fprintf(stderr, "error: %s/module.toml: no hash for the index: %s\n", args[4], ps[0].Text)
			return 1
		}
		if _, err := stdout.Write(index.Encode(m, nil)); err != nil {
			fmt.Fprintf(stderr, "agentbox internal module-index: %v\n", err)
			return 1
		}
		return 0
	case args[0] == "save" && len(args) == 7:
		m, err := loadModule(args[3], args[4], args[5], args[6])
		if err != nil || index.Save(args[1], args[2], m) != nil {
			return 1
		}
		return 0
	case args[0] == "add" && len(args) >= 3:
		if index.Add(args[1], args[2], args[3:]) != nil {
			return 1
		}
		return 0
	}
	fmt.Fprint(stderr, usage)
	return 2
}
