// Package settings reads the Settings: config.toml, and the env/<repo>.toml
// file of a repository. Both have the kind config of the TOML reader
// (internal/toml).
//
// Load gives the value of each known key for bash, and the place of each
// value. The place is "<file>:<line>", or "environment". It is
// "environment" when a value that bash already has wins over the file.
// Bash gives its values on the standard input of "agentbox internal
// settings-read" (cmd/agentbox). settings_load (lib/config.sh) reads the
// records.
package settings

import (
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/toml"
)

// Environment is the place of a value that bash had before the read: from
// the environment, or from an earlier read.
const Environment = "environment"

// Request is one read of the Settings.
type Request struct {
	// Schema is the schema file of the kind config.
	Schema string
	// File is the settings file. Empty: no file. Then Load only splits
	// the lists of Set.
	File string
	// Warn: a key of the file that is not in Keys or Quiet gets a warning.
	Warn bool
	// Keys are the keys to read.
	Keys []string
	// Quiet are the keys that get no warning. A key that ends with "*" is
	// a prefix: it covers each key that starts with it.
	Quiet []string
	// Set has the values that bash has for some of Keys. Such a value wins
	// over the file.
	Set map[string]string
}

// Value is the value of one key, as bash gets it.
//
// Place has one of these forms:
//   - "<file>:<line>": a value of the file.
//   - Environment: a key of the file with a value of Set.
//   - empty: a key that is not in the file. Then the value is a list of
//     Set, after the split.
type Value struct {
	Key   string
	Value string
	Place string
}

// Result is the result of Load: the values in the order of Request.Keys,
// and the warnings in the order of the file.
type Result struct {
	Values   []Value
	Warnings []string
}

// BadFile is a settings file with errors. Messages has one line for each
// error: "<file>:<line>: <message> (<code>)", or "<file>: ..." with no
// line, as toml_load (lib/toml.sh) prints them.
type BadFile struct {
	Messages []string
}

func (e *BadFile) Error() string { return strings.Join(e.Messages, "\n") }

// Load reads the Settings of r. A bad file gives a *BadFile. Another error
// is a failure of the reader.
func Load(r Request) (Result, error) {
	lists, err := toml.SchemaKeys(r.Schema, "list")
	if err != nil {
		return Result{}, err
	}
	var res Result
	values := map[string]string{}
	places := map[string]string{}
	for k, v := range r.Set {
		values[k] = v
	}
	if r.File != "" {
		if _, err := os.ReadFile(r.File); err != nil {
			return Result{}, &BadFile{Messages: []string{"error: cannot read " + r.File}}
		}
		recs, err := toml.Read(r.Schema, "config", r.File)
		if err != nil {
			return Result{}, err
		}
		var bad BadFile
		for _, rec := range recs {
			if rec.Type != "error" {
				continue
			}
			at := r.File + ":" + strconv.Itoa(rec.Line)
			if rec.Line == 0 {
				at = r.File
			}
			bad.Messages = append(bad.Messages, fmt.Sprintf("%s: %s (%s)", at, rec.Text, rec.Key))
		}
		if len(bad.Messages) > 0 {
			return Result{}, &bad
		}
		for _, rec := range recs {
			at := r.File + ":" + strconv.Itoa(rec.Line)
			if !slices.Contains(r.Keys, rec.Key) {
				if r.Warn && !quiet(rec.Key, r.Quiet) {
					res.Warnings = append(res.Warnings, fmt.Sprintf("%s: unknown key '%s', ignored (unknown-key)", at, rec.Key))
				}
				continue
			}
			if _, ok := r.Set[rec.Key]; ok {
				places[rec.Key] = Environment
				continue
			}
			values[rec.Key] = rec.Text
			places[rec.Key] = at
		}
	}
	seen := map[string]bool{}
	for _, key := range r.Keys {
		if seen[key] {
			continue
		}
		seen[key] = true
		v, ok := values[key]
		if !ok {
			continue
		}
		list := slices.Contains(lists, key) && v != ""
		if list {
			v = SplitList(v)
		}
		if places[key] == "" && !list {
			// A value of Set that is not in the file and is not a list:
			// bash keeps it as it is.
			continue
		}
		res.Values = append(res.Values, Value{Key: key, Value: v, Place: places[key]})
	}
	return res, nil
}

// quiet is true when one of the quiet keys covers key.
func quiet(key string, keys []string) bool {
	for _, q := range keys {
		if p, ok := strings.CutSuffix(q, "*"); ok && strings.HasPrefix(key, p) || key == q {
			return true
		}
	}
	return false
}

// SplitList splits a list setting at spaces, tabs, commas and new lines,
// and joins the items with one space. A value from the environment can
// have each of these separators.
func SplitList(v string) string {
	return strings.Join(strings.FieldsFunc(v, func(r rune) bool {
		return r == ' ' || r == '\t' || r == ',' || r == '\n' || r == '\r'
	}), " ")
}
