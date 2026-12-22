package setupmenu

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"

	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/manifest/index"
	"github.com/kuza/agentbox/internal/oldfiles"
	"github.com/kuza/agentbox/internal/stopsignal"
	"github.com/kuza/agentbox/internal/toml"
)

// The items "s" (save), "o" (old files) and "g" (add a Module from git).

// save writes the pending changes (setup_save). All changes go into a work
// copy, and one rename puts it over the file: a stop half way leaves the
// file as it was. A config.toml that is a link stays one: the menu changes
// the file that it points to. On a failure, the menu stores no Secret and
// keeps the changes: "s" tries again. true: the menu ends.
//
// The keys and the Secrets go in the order of their names.
func (mn *Menu) save() bool {
	if !mn.changed() {
		mn.say("agentbox: nothing to save")
		return true
	}
	failed := false
	if len(mn.pending) > 0 {
		if !mn.saveConfig() {
			fmt.Fprintf(mn.errw, "error: could not write %s; nothing saved\n", mn.paths.ConfigFile)
			return false
		}
		// One time: the menu no longer changes config.env of v0.1.x.
		note := filepath.Join(mn.paths.Home, ".setup-toml-noted")
		if isFile(mn.paths.ConfigOld) && !lexists(note) {
			mn.say("agentbox: note: setup now saves your settings only in %s. It does not change %s. The old files stay. To remove them, use agentbox setup, item o.",
				mn.paths.ConfigFile, mn.paths.ConfigOld)
			if f, err := os.OpenFile(note, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o666); err == nil {
				f.Close()
			}
		}
	}
	// Only the Secrets that a Module lists now, on or not: a Secret for an
	// owner that is no longer in GH_OWNERS is not stored, and the save says
	// so.
	wanted := map[string]bool{}
	forEach := map[string]string{}
	for _, n := range mn.moduleNames() {
		in := mn.info(n)
		if in.bad {
			continue
		}
		for _, s := range in.secrets {
			wanted[s] = true
		}
		for _, s := range in.forEach {
			forEach[s] = n
		}
	}
	names := make([]string, 0, len(mn.secrets))
	for s := range mn.secrets {
		names = append(names, s)
	}
	sort.Strings(names)
	for _, s := range names {
		if !wanted[s] {
			mn.say("agentbox: not storing the Podman secret %s: no module uses it now", s)
			delete(mn.secrets, s)
			continue
		}
		if err := mn.ports.Secrets.Store(s, []byte(mn.secrets[s])); err != nil {
			fmt.Fprintf(mn.errw, "error: could not store the Podman secret %s\n", s)
			failed = true
			continue
		}
		mn.say("agentbox: stored the Podman secret %s", s)
		// The index of the Module keeps the name for agentbox uninstall.
		if m, ok := forEach[s]; ok && !mn.indexAdd(m, s) {
			fmt.Fprintf(mn.errw, "agentbox: warning: cannot write the index of MCP module '%s': agentbox uninstall can leave %s\n", m, s)
		}
		delete(mn.secrets, s)
	}
	clear(mn.pending)
	clear(mn.file)
	clear(mn.at)
	clear(mn.has)
	mn.prime()
	if failed {
		return false
	}
	mn.say("agentbox: the next agentbox start applies it; open sessions keep what they started with")
	return true
}

// indexAdd adds the for_each Secret to the cache index of the Module, in
// the place where the menu reads the Module (mcp_index_save --add).
func (mn *Menu) indexAdd(name, secret string) bool {
	cache, _ := mn.env("XDG_CACHE_HOME")
	if cache == "" {
		home, _ := mn.env("HOME")
		cache = filepath.Join(home, ".cache")
	}
	dir := filepath.Join(cache, "agentbox", "modules")
	file := filepath.Join(dir, name)
	if d, ok := mn.find(name, mn.places(name)); ok && mn.kind(d) == "git" {
		file = filepath.Join(dir, "git", name)
	}
	return index.Add(file, dir+".lock", []string{secret}) == nil
}

// tempFiles are the temporary files of a save: the work copy and the
// file of each key (configSet). A stop signal removes them.
type tempFiles struct {
	mu    sync.Mutex
	paths []string
}

// create makes a temporary file as os.CreateTemp, and keeps its path. It
// holds the lock. The signal handler (removeAndExit) holds the lock until
// the exit: thus it removes the file, or the file never comes.
func (t *tempFiles) create(dir, pattern string) (string, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	f, err := os.CreateTemp(dir, pattern)
	if err != nil {
		return "", err
	}
	t.paths = append(t.paths, f.Name())
	return f.Name(), f.Close()
}

// removeAndExit removes each temporary file and exits with status. It
// keeps the lock until the exit: no create can come after the removal.
func (t *tempFiles) removeAndExit(status int) {
	t.mu.Lock()
	for _, p := range t.paths {
		os.Remove(p)
	}
	os.Exit(status)
}

// removeAll removes each temporary file.
func (t *tempFiles) removeAll() {
	t.mu.Lock()
	defer t.mu.Unlock()
	for _, p := range t.paths {
		os.Remove(p)
	}
	t.paths = nil
}

// saveConfig writes the pending keys into config.toml through a work copy.
// A Ctrl-C (or a SIGTERM) during the save removes the temporary files,
// and the file stays as it was. The exit status is then 130, as before.
func (mn *Menu) saveConfig() bool {
	mn.temps = &tempFiles{}
	defer mn.temps.removeAll()
	stop := make(chan os.Signal, 1)
	done := make(chan struct{})
	stopsignal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		select {
		case <-stop:
			mn.temps.removeAndExit(130)
		case <-done:
		}
	}()
	defer func() {
		signal.Stop(stop)
		close(done)
	}()
	target := fullPath(mn.paths.ConfigFile)
	if os.MkdirAll(filepath.Dir(target), 0o777) != nil {
		return false
	}
	work, err := mn.temps.create(filepath.Dir(target), filepath.Base(target)+".*")
	if err != nil {
		return false
	}
	ok := false
	if st, err := os.Stat(target); err == nil && st.Mode().IsRegular() {
		ok = copyFile(target, work) == nil && os.Chmod(work, st.Mode().Perm()) == nil
	} else {
		ok = copyFile(filepath.Join(mn.paths.ScriptDir, "config.toml.example"), work) == nil
	}
	if !ok || !mn.apply(work) {
		return false
	}
	st, err := os.Stat(target)
	switch {
	case err == nil && st.Mode().IsRegular() && sameContent(work, target):
		// No change of the bytes: no .bak, and no message.
	case err == nil && st.Mode().IsRegular():
		if copyFile(target, target+".bak") != nil || os.Chmod(target+".bak", st.Mode().Perm()) != nil ||
			os.Chtimes(target+".bak", st.ModTime(), st.ModTime()) != nil || os.Rename(work, target) != nil {
			return false
		}
		mn.say("agentbox: saved %s (the previous one is %s.bak)", mn.paths.ConfigFile, target)
	default:
		if os.Rename(work, target) != nil {
			return false
		}
		mn.say("agentbox: saved %s", mn.paths.ConfigFile)
	}
	return true
}

// apply applies the pending keys to the work copy, one key at a time, and
// stops at the first key that the edit refuses (setup_apply). It reads the
// real file first: an error then names it, not the work copy.
func (mn *Menu) apply(work string) bool {
	if isFile(mn.paths.ConfigFile) && !mn.tomlLoad(mn.paths.ConfigFile) {
		return false
	}
	var lists []string
	for k := range mn.lists {
		lists = append(lists, k)
	}
	sort.Strings(lists)
	keys := make([]string, 0, len(mn.pending))
	for k := range mn.pending {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		c := mn.pending[k]
		e := toml.Edit{Key: k, Name: mn.paths.ConfigFile, Lists: lists, TrueWhenUnset: []string{"AB_CHECK_UPDATES", "AB_WARNINGS_ASK"}}
		if c == "unset" {
			e.Unset = true
		} else {
			e.Value = strings.TrimPrefix(c, "set ")
		}
		if !mn.configSet(work, e) {
			return false
		}
	}
	return true
}

// configSet changes one key of the work copy (config_set of lib/config.sh).
// The new file replaces the work copy only when the TOML reader can read
// it.
func (mn *Menu) configSet(work string, e toml.Edit) bool {
	if !mn.tomlLoad(work) {
		fmt.Fprintf(mn.errw, "error: %s: cannot change %s (see the error above)\n", e.Name, e.Key)
		return false
	}
	out, changed, err := toml.SetLine(mn.paths.configSchema(), work, e)
	var refused *toml.Refused
	switch {
	case errors.As(err, &refused):
		fmt.Fprintln(mn.errw, refused.Message)
		return false
	case err != nil:
		fmt.Fprintf(mn.errw, "error: %s: cannot change %s: %v\n", e.Name, e.Key, err)
		return false
	case !changed:
		return true
	}
	tmp, err := mn.temps.create(filepath.Dir(work), filepath.Base(work)+".*")
	if err != nil {
		return false
	}
	werr := os.WriteFile(tmp, out, 0o600)
	st, serr := os.Stat(work)
	if werr != nil || serr != nil || !mn.tomlLoad(tmp) ||
		os.Chmod(tmp, st.Mode().Perm()) != nil || os.Rename(tmp, work) != nil {
		os.Remove(tmp)
		fmt.Fprintf(mn.errw, "error: %s: could not set %s\n", e.Name, e.Key)
		return false
	}
	return true
}

// tomlLoad reads path as a settings file (toml_load config of lib/toml.sh).
// It writes each error of the file to the error output. false: the file
// has an error, or the reader cannot read it.
func (mn *Menu) tomlLoad(path string) bool {
	if _, err := os.ReadFile(path); err != nil {
		fmt.Fprintf(mn.errw, "error: cannot read %s\n", path)
		return false
	}
	recs, err := toml.Read(mn.paths.configSchema(), "config", path)
	if err != nil {
		fmt.Fprintf(mn.errw, "agentbox internal toml-read: %v\nerror: %s: the TOML reader failed\n", err, path)
		return false
	}
	ok := true
	for _, r := range recs {
		if r.Type != "error" {
			continue
		}
		ok = false
		// Line 0: a value in an inline table has no line.
		at := fmt.Sprintf("%s:%d", path, r.Line)
		if r.Line == 0 {
			at = path
		}
		fmt.Fprintf(mn.errw, "%s: %s (%s)\n", at, r.Text, r.Key)
	}
	return ok
}

// fullPath is realpath -m of path, or path when realpath fails.
func fullPath(path string) string {
	out, err := exec.Command("realpath", "-m", "--", path).Output()
	if err != nil {
		return path
	}
	return strings.TrimRight(string(out), "\n")
}

func copyFile(from, to string) error {
	data, err := os.ReadFile(from)
	if err != nil {
		return err
	}
	f, err := os.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o666)
	if err != nil {
		return err
	}
	_, err = f.Write(data)
	return errors.Join(err, f.Close())
}

func sameContent(a, b string) bool {
	x, err1 := os.ReadFile(a)
	y, err2 := os.ReadFile(b)
	return err1 == nil && err2 == nil && string(x) == string(y)
}

// --- The old files -----------------------------------------------------------

// oldFilesCount gives the number of old files of v0.1.x that can go now.
func (mn *Menu) oldFilesCount() int {
	count := 0
	for _, it := range oldfiles.List(&mn.convert, mn.paths.Home, mn.paths.ABConfig) {
		if it.Why == "" {
			count++
		}
	}
	return count
}

// removeOldFiles runs the item "o" (setup_old_files). It shows the old
// files that can go and the files that stay, with their reasons, and
// removes the first ones after a yes. The removal acts at once, and the
// pending changes of the menu stay.
func (mn *Menu) removeOldFiles() {
	var goes, kept []string
	for _, it := range oldfiles.List(&mn.convert, mn.paths.Home, mn.paths.ABConfig) {
		if it.Why == "" {
			goes = append(goes, it.Path)
		} else {
			kept = append(kept, it.Path+": "+it.Why)
		}
	}
	if len(goes) == 0 {
		mn.say("  no old file can go now")
		return
	}
	mn.say("These old files of v0.1.x can go:")
	for _, p := range goes {
		mn.say("  %s", p)
	}
	if len(kept) > 0 {
		mn.say("Not removed:")
		for _, p := range kept {
			mn.say("  %s", p)
		}
	}
	mn.say("After this, agentbox rollback to v0.1.x does not find your settings.")
	mn.say("A rollback to v0.2.x still works: it reads the TOML files.")
	if reply, ok := mn.read("remove these files? [y/N] "); !ok || !yes(reply) {
		return
	}
	oldfiles.Remove(&mn.convert, mn.paths.Home, mn.paths.ABConfig, goes, mn.out, mn.errw)
}

// --- Add a Module from git ---------------------------------------------------

// addFromGit runs the item "g" (setup_git_add). It asks for the URL, the
// name and an optional subdir, with no ref. A value that a rule refuses
// ends the item with the reason, before the write. Then the item clones
// the Module and shows the consent screen (allow). After a no, or with no
// network, the source file stays, and the menu shows the Module in its
// state. It gives the status of a signal that stopped it, or 0.
func (mn *Menu) addFromGit() int {
	notAdded := func(reason string) int {
		t, cut := manifest.Shown(reason, 400)
		if cut {
			t += "..."
		}
		mn.say("  not added: %s", t)
		return 0
	}
	url, ok := mn.ask("URL of the git repository (https://, ssh:// or user@host:path; empty: cancel): ")
	if !ok {
		return 0
	}
	if url == "" {
		mn.say("  nothing added")
		return 0
	}
	if reason, ok := gitCheckValues(url); !ok {
		return notAdded(reason)
	}
	name, ok := mn.ask("name of the module (a-z, 0-9 and single '-'): ")
	if !ok {
		return 0
	}
	if reason, ok := mn.sync.AddNameOK(name); !ok {
		return notAdded(reason)
	}
	sub, ok := mn.ask("directory of the module in the repository (empty: the root): ")
	if !ok {
		return 0
	}
	if reason, ok := mn.sync.Add(name, url, sub); !ok {
		return notAdded(reason)
	}
	mn.say("agentbox: wrote %s/%s.toml", mn.paths.sourcesDir(), name)
	return mn.allow(name)
}

// ask is read with no white space at the start and at the end.
func (mn *Menu) ask(prompt string) (string, bool) {
	reply, ok := mn.read(prompt)
	return trimSpace(reply), ok
}
