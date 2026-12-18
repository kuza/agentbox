// Package manifesttest runs a golden case of tests/manifest through the Go
// package manifest, and gives the dump of tests/manifest/README. The bash
// runner (test_manifest_conformance, tests/run.sh) runs each case through
// mcp_load and through this package ("agentbox internal manifest-case").
// The Go test of this package runs the cases too.
package manifesttest

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/settings"
)

// Case is one case of tests/manifest.
type Case struct {
	// Dir is the directory of the case: context, settings.toml. A
	// relative path in settings.toml names a file of the case.
	Dir string
	// ModuleDir is the directory with module.toml, as the bash runner
	// makes it. Empty: Dir.
	ModuleDir string
	// SchemaDir is the directory of the schemas (lib/toml-schema).
	SchemaDir string
	// ConfigFile is the settings file that the message of a missing
	// Setting names.
	ConfigFile string
}

// Result is the result of a case.
type Result struct {
	// Dump is the content of expected or expected.err.
	Dump string
	// Message is the message of the problem (MCP_PROBLEM of mcp_load).
	// Empty at status 0.
	Message string
}

// Run runs the case c.
func Run(c Case) (Result, error) {
	ctx, err := os.ReadFile(filepath.Join(c.Dir, "context"))
	if err != nil {
		return Result{}, err
	}
	var name, origin string
	declared := false
	for _, line := range strings.Split(string(ctx), "\n") {
		k, v, _ := strings.Cut(line, "=")
		switch k {
		case "name":
			name = v
		case "origin":
			origin = v
		case "view":
			declared = v == "declared"
		}
	}
	src := manifest.Source{Name: name, Dir: c.ModuleDir, SchemaDir: c.SchemaDir}
	if src.Dir == "" {
		src.Dir = c.Dir
	}
	switch origin {
	case "shared":
		src.Origin = manifest.Shared
	case "local":
		src.Origin = manifest.Local
	case "git":
		src.Origin = manifest.Git
	default:
		return Result{}, fmt.Errorf("%s: context: no origin shared, local or git", c.Dir)
	}
	m, err := manifest.Load(os.DirFS(src.Dir), src)
	if err != nil {
		return Result{}, err
	}
	if declared {
		if ps := m.Problems(); len(ps) > 0 {
			return Result{Dump: errorDump(2, ps, src.Dir), Message: ps[0].Text}, nil
		}
		return Result{Dump: declaredDump(m.Declared())}, nil
	}
	s := manifest.Settings{}
	file := filepath.Join(c.Dir, "settings.toml")
	if _, err := os.Stat(file); err == nil {
		res, err := settings.Load(settings.Request{
			Schema: filepath.Join(c.SchemaDir, "config.toml"), File: file, Keys: m.SettingKeys(),
		})
		var bad *settings.BadFile
		if errors.As(err, &bad) {
			return Result{}, fmt.Errorf("%s: %s", file, bad)
		} else if err != nil {
			return Result{}, err
		}
		for _, v := range res.Values {
			if !m.Reserved(v.Key) {
				s[v.Key] = manifest.Value{Text: v.Value, Place: v.Place}
			}
		}
	}
	e := manifest.New(manifest.Deps{Host: manifest.OSHost{}})
	v := e.View(context.Background(), m, s, manifest.Where{Base: c.Dir, ConfigFile: c.ConfigFile})
	if st := v.Status(); st != 0 {
		return Result{Dump: errorDump(st, v.Problems, src.Dir), Message: v.Message()}, nil
	}
	return Result{Dump: viewDump(v)}, nil
}

// errorDump gives expected.err: the status, then the problems. At status
// 2, the first Broken problem, with its file relative to the directory of
// the Module. At status 1, each problem.
func errorDump(status int, ps []manifest.Problem, dir string) string {
	out := "status=" + strconv.Itoa(status) + "\n"
	for _, p := range ps {
		switch {
		case status == 1:
			out += p.Key + ": " + p.Code + "\n"
		case p.Kind == manifest.Broken:
			at := strings.TrimPrefix(p.File, dir+string(filepath.Separator))
			if p.Line > 0 {
				at += ":" + strconv.Itoa(p.Line)
			}
			return out + at + ": " + p.Code + "\n"
		}
	}
	return out
}

// dump collects the lines of a dump.
type dump []string

// add adds the line "<key>=<value>", with the escapes. An empty value
// gives no line, except with all.
func (d *dump) add(key, value string, all bool) {
	if value == "" && !all {
		return
	}
	esc := strings.NewReplacer(`\`, `\\`, "\n", `\n`, "=", `\=`)
	*d = append(*d, esc.Replace(key)+"="+esc.Replace(value))
}

// String gives the lines sorted by bytes, each with a newline.
func (d dump) String() string {
	sort.Strings(d)
	var b strings.Builder
	for _, line := range d {
		b.WriteString(line + "\n")
	}
	return b.String()
}

func flag(b bool) string {
	if b {
		return "1"
	}
	return ""
}

func viewDump(v manifest.View) string {
	var d dump
	d.add("description", v.Description, false)
	for _, s := range v.Settings {
		d.add("settings."+s.Key, s.Value, true)
		d.add("settings."+s.Key+".required", flag(s.Required), false)
		d.add("settings."+s.Key+".help", s.Help, false)
		for f, fv := range s.Fields {
			d.add("field."+s.Key+"."+f, fv, false)
		}
		if s.List {
			d.add("items."+s.Key, strings.Join(s.Items, " "), false)
		}
		d.add("short."+s.Key, s.Short, false)
	}
	for i, s := range v.Servers {
		p := "servers." + strconv.Itoa(i)
		d.add(p+".name", s.Name, false)
		d.add(p+".url", s.URL, false)
		d.add(p+".caller", flag(s.Caller), false)
		d.add(p+".description", s.Description, false)
	}
	for i, s := range v.Secrets {
		d.add("secrets."+strconv.Itoa(i), s, false)
	}
	for k, h := range v.SecretHelp {
		d.add("secret_help."+k, h, false)
	}
	for k, n := range v.SecretNames {
		d.add("secret."+k, n, false)
	}
	for i, s := range v.OwnSecrets {
		d.add("own_secrets."+strconv.Itoa(i), s, false)
	}
	d.add("caller_secret", v.CallerSecret, false)
	for _, img := range v.Images {
		d.add("image."+img.Name, img.Ref, false)
	}
	for i, h := range v.Egress {
		d.add("egress."+strconv.Itoa(i), h, false)
	}
	return d.String()
}

func declaredDump(decl manifest.Declared) string {
	var d dump
	for i, s := range decl.Servers {
		p := "servers." + strconv.Itoa(i)
		d.add(p+".name", s.Name, false)
		d.add(p+".url", s.URL, false)
		d.add(p+".caller", flag(s.Caller), false)
		d.add(p+".for_each", s.ForEach, false)
	}
	for i, e := range decl.Egress {
		p := "egress." + strconv.Itoa(i)
		d.add(p, e.Host, false)
		d.add(p+".from", strings.Join(e.From, " "), false)
		d.add(p+".warnings", strings.Join(e.Warnings, " "), false)
	}
	for i, s := range decl.Secrets {
		d.add("secrets."+strconv.Itoa(i), s, false)
	}
	for i, s := range decl.OwnSecrets {
		d.add("own_secrets."+strconv.Itoa(i), s, false)
	}
	d.add("caller_secret", decl.CallerSecret, false)
	for _, img := range decl.Images {
		d.add("image."+img.Name, img.Ref, false)
	}
	d.add("code", flag(decl.Code), false)
	return d.String()
}
