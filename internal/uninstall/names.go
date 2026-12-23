package uninstall

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/manifest/index"
	"github.com/kuza/agentbox/internal/sources"
	"github.com/kuza/agentbox/internal/toml"
)

// kind is what moduleNames gives.
type kind int

const (
	// kindImages: the images of the shared Modules and of the Modules in
	// mcp.local/.
	kindImages kind = iota
	// kindGitImages: the images of the Modules from git.
	kindGitImages
	// kindSecrets: the Secrets of all Modules, also of the Modules from git.
	kindSecrets
	// kindPins: the images that only an image pin in the settings file
	// names, of all Modules.
	kindPins
)

// nameRE is the filter for a name of an image or a Secret. A name from an
// index file is data: it must not be an option or a pattern.
var nameRE = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._:/@-]*$`)

// forEachRE finds a for_each in a Manifest that agentbox cannot read.
var forEachRE = regexp.MustCompile(`(?m)^[ \t\r\v\f]*for_each[ \t\r\v\f]*=`)

// config is the settings file of the user.
type config struct {
	file string // the file, for the messages
	ok   bool   // false: agentbox cannot read the file
	// values has the values of the file, not of the environment.
	values manifest.Settings
}

// settings gives the values of the settings file. It reads the file one
// time.
func (u *Uninstall) settings() *config {
	if u.config == nil {
		u.config = u.readConfig()
	}
	return u.config
}

// readConfig reads the values of the settings file. When it cannot read
// the file, the reason goes to stderr. No file gives no values.
func (u *Uninstall) readConfig() *config {
	c := &config{file: u.paths.ConfigFile, values: manifest.Settings{}}
	// Before the first start of v0.2.0 or later, config.env is not
	// converted: read a converted copy of it, and change no file.
	old := !sources.IsFile(c.file) && sources.IsFile(u.paths.ConfigOld)
	if old {
		c.file = u.paths.ConfigOld
	}
	if !sources.IsFile(c.file) {
		c.ok = true
		return c
	}
	schemas := filepath.Join(u.paths.Root, "lib", "toml-schema")
	path := c.file
	if old {
		tmp, err := u.convert(filepath.Join(schemas, "config.toml"), c.file)
		if err != nil {
			fmt.Fprintln(u.errw, err)
			return c
		}
		defer os.Remove(tmp)
		path = tmp
	}
	f, ok := sources.Read(schemas, "config", path, u.errw)
	if !ok {
		return c
	}
	c.ok = true
	for k, v := range f.Values {
		at := c.file
		// The lines of a converted file are not the lines of config.env.
		if !old {
			at += ":" + strconv.Itoa(f.Lines[k])
		}
		c.values[k] = manifest.Value{Text: v, Place: at}
	}
	return c
}

// convert writes the TOML form of the settings file old of v0.1.x to a
// temporary file. The error has the lines that name the faults.
func (u *Uninstall) convert(schema, old string) (string, error) {
	c, err := toml.ConvertOld(schema, "keys", old)
	if err != nil {
		return "", fmt.Errorf("error: the conversion of %s to TOML failed: %w", old, err)
	}
	if c.Failed {
		return "", fmt.Errorf("%s", strings.Join(c.Messages, "\n"))
	}
	tmp, err := os.CreateTemp("", "agentbox-uninstall.*")
	if err != nil {
		return "", fmt.Errorf("error: %w", err)
	}
	u.kids.CleanOnSignal(tmp.Name())
	_, err = tmp.Write(c.Out)
	if cerr := tmp.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(tmp.Name())
		return "", fmt.Errorf("error: %w", err)
	}
	return tmp.Name(), nil
}

// place is a directory with Modules.
type place struct {
	dir    string
	origin manifest.Origin
}

// moduleNames gives the images or the Secrets of the Modules, sorted, each
// one time. What it cannot find goes to errw. The names come from:
//
//   - the index files: module.index of each shared Module of this release,
//     and the files of the cache, also for a Module that is gone;
//   - the Inventory of each Manifest that agentbox can read. The Secrets
//     with for_each and the image pins come from the settings file.
//
// A Module of yours and the shared Module of that name both count. An
// old-format Module has no Manifest: its images and Secrets stay, and
// errw gets a message. moduleNames never reads or runs an mcp.sh.
func (u *Uninstall) moduleNames(k kind, errw io.Writer) []string {
	shared := filepath.Join(u.paths.Root, "mcp")
	cache := filepath.Join(u.paths.cache(), "modules")
	store := consent.Store{Home: u.paths.Home}
	what, list, keys := "images", "images", []string{"images"}
	places := []place{{filepath.Join(u.paths.Home, "mcp.local"), manifest.Local}, {shared, manifest.Shared}}
	var files []string
	for _, n := range moduleDirs(shared) {
		files = append(files, filepath.Join(shared, n, "module.index"))
	}
	indexes := func(dir string) (out []string) {
		for _, n := range moduleDirs(dir) {
			out = append(out, filepath.Join(dir, n))
		}
		return out
	}
	gitCache := filepath.Join(cache, "git")
	gitPlace := place{store.LinkDir(), manifest.Git}
	switch k {
	case kindImages:
		files = append(files, indexes(cache)...)
	case kindGitImages:
		places, files = []place{gitPlace}, indexes(gitCache)
	case kindPins:
		places, files = append(places, gitPlace), nil
	case kindSecrets:
		what, list, keys = "secrets", "secret ls", index.SecretKeys
		places = append(places, gitPlace)
		files = slices.Concat(files, indexes(cache), indexes(gitCache))
	}
	yourself := "remove them yourself (podman " + list + ")."
	note := func(format string, a ...any) { fmt.Fprintf(errw, "agentbox: "+format+"\n", a...) }

	// The index has only the for_each names of the starts and of setup, not
	// those of a token from before v0.2.1.
	onlyIndex := func(why, name string) {
		note("%s, so it removes only the secrets of the list settings of MCP module '%s' that its index has."+
			" If you have other such secrets, remove them yourself (podman secret ls).", why, name)
	}

	var found []string
	for _, f := range files {
		if !sources.IsFile(f) {
			continue
		}
		data, err := os.ReadFile(f)
		if err != nil {
			note("cannot read %s, so its %s stay: if they are on this host, %s", f, what, yourself)
			continue
		}
		// A damaged file gives the pairs that it has.
		fields, _ := index.Read(data)
		found = append(found, index.Values(fields, keys...)...)
	}
	for _, p := range places {
		for _, name := range moduleDirs(p.dir) {
			dir := filepath.Join(p.dir, name)
			file := filepath.Join(dir, "module.toml")
			if !sources.IsFile(file) {
				if p.origin != manifest.Git && sources.IsFile(filepath.Join(dir, "mcp.sh")) {
					note("MCP module '%s' (%s) has the old format, with no module.toml. Thus agentbox does not know its %s and keeps them. If they are on this host, %s",
						name, dir, what, yourself)
				}
				continue
			}
			m, why := u.load(p.origin, name, dir, store)
			if why == "" {
				inv := u.inventory(m)
				switch k {
				case kindPins:
					found = append(found, inv.Pins...)
					continue
				case kindImages, kindGitImages:
					found = append(found, inv.Images...)
					continue
				}
				found = slices.Concat(found, inv.Secrets, inv.ForEachSecrets)
				if len(inv.Patterns) > 0 {
					onlyIndex(inv.Problems[0].Text, name)
				}
				continue
			}
			// Only an index has the names of a broken Module. The index of
			// the release is of the shared Module, not of yours.
			at, where := filepath.Join(cache, name), shared+" or "+cache
			if p.origin == manifest.Git {
				at, where = filepath.Join(gitCache, name), gitCache
			}
			if sources.IsFile(at) || p.origin == manifest.Shared && sources.IsFile(filepath.Join(dir, "module.index")) {
				if data, err := os.ReadFile(file); k == kindSecrets && (err != nil || forEachRE.Match(data)) {
					onlyIndex(why, name)
				}
				continue
			}
			note("%s. There is no index of MCP module '%s' (in %s) either, so agentbox keeps its %s. If they are on this host, %s",
				why, name, where, what, yourself)
		}
	}
	found = slices.DeleteFunc(found, func(n string) bool { return !nameRE.MatchString(n) })
	slices.Sort(found)
	return slices.Compact(found)
}

// load reads the Manifest of the Module in dir. why is the reason when
// agentbox cannot read it.
func (u *Uninstall) load(origin manifest.Origin, name, dir string, store consent.Store) (m *manifest.Module, why string) {
	if origin == manifest.Git {
		link, _ := store.Link(name)
		if link.Dir == "" {
			return nil, "the link " + dir + " does not name an installed version of the module"
		}
		dir = link.Dir
	}
	m, err := manifest.Load(os.DirFS(dir), manifest.Source{Name: name, Origin: origin, Dir: dir,
		SchemaDir: filepath.Join(u.paths.Root, "lib", "toml-schema")})
	if err != nil {
		return nil, fmt.Sprintf("%s: the reader of the manifest failed: %v", filepath.Join(dir, "module.toml"), err)
	}
	if ps := m.Problems(); len(ps) > 0 {
		return nil, ps[0].Text
	}
	return m, ""
}

// inventory gives the Inventory of m with the values of the settings file.
// When agentbox cannot read the settings file, each Secret with for_each is
// a pattern.
func (u *Uninstall) inventory(m *manifest.Module) manifest.Inventory {
	c := u.settings()
	s := manifest.Settings{}
	where := manifest.Where{ConfigFile: c.file, Home: u.paths.Home, Path: filepath.SplitList(os.Getenv("PATH"))}
	for _, key := range m.SettingKeys() {
		if v, ok := c.values[key]; ok && !m.Reserved(key) {
			s[key] = v
		}
	}
	inv := u.engine.Inventory(context.Background(), m, s, where)
	if !c.ok {
		inv.ForEachSecrets, inv.Patterns = nil, m.SecretPatterns()
		inv.Problems = []manifest.Problem{{Text: "agentbox cannot read " + c.file}}
	}
	return inv
}

// moduleDirs gives the entries of dir with the name of a Module, in the
// order of their bytes. Another name, for example a temporary file of an
// index with a dot, does not count.
func moduleDirs(dir string) []string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []string
	for _, e := range entries {
		if sources.NameRE.MatchString(e.Name()) {
			out = append(out, e.Name())
		}
	}
	return out
}
