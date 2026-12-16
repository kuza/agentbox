package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"

	"github.com/kuza/agentbox/internal/oldfiles"
	"github.com/kuza/agentbox/internal/records"
	"github.com/kuza/agentbox/internal/settings"
)

// internalSettingsRead reads the Settings, for settings_load
// (lib/config.sh):
//
//	agentbox internal settings-read <schema file> <file> <warn: 0|1> <keys...> -- <quiet keys...>
//
// An empty <file> is no file. The standard input has the values that bash
// has for some of <keys>: the key and the value, each with a NUL at its
// end. Each record has four fields: the type (value or warning), the key,
// the value or the message, and the place (settings.Value). Exit 2: the
// file is bad, with the errors on stderr, and no record. Another exit
// status that is not 0 is a failure of the reader.
func internalSettingsRead(args []string, stdout, stderr io.Writer) int {
	return settingsRead(args, os.Stdin, stdout, stderr)
}

func settingsRead(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	const usage = "agentbox internal settings-read: usage: settings-read <schema file> <file> <warn: 0|1> <keys...> -- <quiet keys...>\n"
	if len(args) < 3 || (args[2] != "0" && args[2] != "1") {
		fmt.Fprint(stderr, usage)
		return 2
	}
	sep := slices.Index(args, "--")
	if sep >= 0 && sep < 3 {
		fmt.Fprint(stderr, usage)
		return 2
	}
	req := settings.Request{Schema: args[0], File: args[1], Warn: args[2] == "1", Keys: args[3:]}
	if sep >= 0 {
		req.Keys, req.Quiet = args[3:sep], args[sep+1:]
	}
	in, err := io.ReadAll(stdin)
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal settings-read: %v\n", err)
		return 1
	}
	req.Set, err = valuePairs(in)
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal settings-read: %v\n", err)
		return 1
	}
	res, err := settings.Load(req)
	var bad *settings.BadFile
	switch {
	case errors.As(err, &bad):
		for _, m := range bad.Messages {
			fmt.Fprintln(stderr, m)
		}
		return 2
	case err != nil:
		fmt.Fprintf(stderr, "agentbox internal settings-read: %v\n", err)
		if req.File == "" {
			fmt.Fprintf(stderr, "error: the reader of the settings failed\n")
		} else {
			fmt.Fprintf(stderr, "error: %s: the TOML reader failed\n", req.File)
		}
		return 1
	}
	w := records.NewWriter(stdout)
	for _, m := range res.Warnings {
		if err := w.Record("warning", "", m, ""); err != nil {
			fmt.Fprintf(stderr, "agentbox internal settings-read: %v\n", err)
			return 1
		}
	}
	for _, v := range res.Values {
		if err := w.Record("value", v.Key, v.Value, v.Place); err != nil {
			fmt.Fprintf(stderr, "agentbox internal settings-read: %v\n", err)
			return 1
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintf(stderr, "agentbox internal settings-read: %v\n", err)
		return 1
	}
	return 0
}

// valuePairs reads "<key>\0<value>\0" pairs.
func valuePairs(in []byte) (map[string]string, error) {
	set := map[string]string{}
	if len(in) == 0 {
		return set, nil
	}
	if in[len(in)-1] != 0 {
		return nil, errors.New("the input does not end with a NUL")
	}
	fields := bytes.Split(in[:len(in)-1], []byte{0})
	if len(fields)%2 != 0 {
		return nil, errors.New("the input has a key with no value")
	}
	for i := 0; i < len(fields); i += 2 {
		set[string(fields[i])] = string(fields[i+1])
	}
	return set, nil
}

// internalConvertOldFiles converts your files of v0.1.x to TOML, for
// convert_old_files (lib/convert.sh):
//
//	agentbox internal convert-old-files <schema dir> <home dir> <old settings file> <settings file>
//	    <AB_CONFIG> <AB_ENV_DIR is set: 0|1> <AB_ENV_DIR> <env dir> <egress dir> <skills dir> <pi extensions dir>
//
// The arguments are the places of oldfiles.Places. Each record has two
// fields: a type and a text. The records come in this order:
//
//   - warning <message> and say <line>: the messages of the conversion,
//     in their order: a warning of the start, and a line on stderr.
//   - converted <old file> and kept <old file>: each line of the list.
//   - found <old file>: each old file in a place of old files.
//   - partial: the environment directory was not read.
//   - env-dir <directory>: the environment directory that it read.
//
// After a failure that stops the start, the records are the messages,
// then "failed <reason>". Exit 0: the records tell the result. Another
// exit status is a failure to write the records.
func internalConvertOldFiles(args []string, stdout, stderr io.Writer) int {
	if len(args) != 11 || (args[5] != "0" && args[5] != "1") {
		fmt.Fprintf(stderr, "agentbox internal convert-old-files: usage: convert-old-files <schema dir> <home dir>"+
			" <old settings file> <settings file> <AB_CONFIG> <AB_ENV_DIR is set: 0|1> <AB_ENV_DIR>"+
			" <env dir> <egress dir> <skills dir> <pi extensions dir>\n")
		return 2
	}
	p := oldfiles.Places{
		SchemaDir: args[0], Home: args[1], ConfigOld: args[2], Config: args[3], ABConfig: args[4],
		EnvDirSet: args[5] == "1", EnvDir: args[6],
		UserEnvDir: args[7], EgressDir: args[8], SkillsDir: args[9], PiDir: args[10],
	}
	messages, state, err := oldfiles.Convert(p)
	var recs [][]string
	for _, m := range messages {
		recs = append(recs, []string{m.Kind, m.Text})
	}
	if err != nil {
		// Bash reads the records of the messages, then stops the start.
		recs = append(recs, []string{"failed", err.Error()})
		return writeRecords(recs, stdout, stderr)
	}
	for _, old := range slices.Sorted(maps.Keys(state.Listed)) {
		recs = append(recs, []string{state.Listed[old], old})
	}
	for _, old := range slices.Sorted(maps.Keys(state.Found)) {
		recs = append(recs, []string{"found", old})
	}
	if state.Partial {
		recs = append(recs, []string{"partial", ""})
	} else {
		recs = append(recs, []string{"env-dir", state.EnvDir})
	}
	return writeRecords(recs, stdout, stderr)
}

// writeRecords writes the records of convert-old-files, with exit status 0
// or 1.
func writeRecords(recs [][]string, stdout, stderr io.Writer) int {
	w := records.NewWriter(stdout)
	var err error
	for _, r := range recs {
		if err = w.Record(r...); err != nil {
			break
		}
	}
	if err == nil {
		err = w.Flush()
	}
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal convert-old-files: %v\n", err)
		return 1
	}
	return 0
}
