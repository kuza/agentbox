// Package oldfiles converts your files of agentbox v0.1.x to TOML, one
// time, for "agentbox internal convert-old-files" (cmd/agentbox) and
// convert_old_files (lib/convert.sh).
//
// Each old file <name>.conf or <name>.env becomes <name>.toml next to it
// (toml.ConvertOld). The TOML reader reads the new file back before it
// replaces anything. The list file (converted.list) has one line for each
// old file. The line is the path of a converted old file. It is
// "kept <path>" when a TOML file of yours was there first. A file in the
// list is not converted again. A file that cannot be converted gets a
// warning and stays out of the list.
// A flock on the lock file (convert.lock) lets one process convert or
// remove at a time.
//
// Convert gives the messages for the terminal in their order, and the
// state that the removal of the old files needs (lib/convert.sh,
// old_files_list).
package oldfiles

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"

	"github.com/kuza/agentbox/internal/toml"
)

// Places gives the paths that lib/paths.sh and lib/config.sh compute.
type Places struct {
	// SchemaDir is the directory of the schemas (lib/toml-schema).
	SchemaDir string
	// Home is the directory of your files (AB_HOME_DIR). The list and the
	// lock are in it.
	Home string
	// ConfigOld is the settings file of v0.1.x (CONFIG_OLD_FILE).
	ConfigOld string
	// Config is the settings file (CONFIG_FILE).
	Config string
	// ABConfig is the value of AB_CONFIG.
	ABConfig string
	// EnvDir is the value of AB_ENV_DIR, when EnvDirSet. Without it, the
	// environment directory comes from the settings file.
	EnvDir    string
	EnvDirSet bool
	// The default directories of your files.
	UserEnvDir, EgressDir, SkillsDir, PiDir string
}

// Message is one message for the terminal. Kind is Warning (a warning of
// the start) or Say (a line on stderr).
type Message struct {
	Kind string
	Text string
}

// The kinds of a Message.
const (
	Warning = "warning"
	Say     = "say"
)

// The marks of a file in the list.
const (
	Converted = "converted"
	Kept      = "kept"
)

// State is what the removal of the old files needs.
type State struct {
	// Listed: each path of the list -> Converted or Kept.
	Listed map[string]string
	// Found: each old file that Convert found on disk, in a place of old
	// files.
	Found map[string]bool
	// Partial is true when Convert did not read the environment
	// directory: then Found can lack some old files.
	Partial bool
	// EnvDir is the environment directory that Convert read, as a full
	// path with no links. Empty when Partial.
	EnvDir string
}

// todo is an old file to convert.
type todo struct {
	kind, form, old string
}

type run struct {
	p        Places
	list     string
	lock     string
	state    State
	todo     []todo
	messages []Message
}

// Convert converts the old files of p that are not in the list. An error
// is a failure that stops the start: the list or the lock cannot be used.
func Convert(p Places) ([]Message, State, error) {
	r := &run{
		p:     p,
		list:  ListFile(p.Home),
		lock:  filepath.Join(p.Home, "convert.lock"),
		state: State{Found: map[string]bool{}},
	}
	err := r.convert()
	return r.messages, r.state, err
}

func (r *run) warn(format string, a ...any) {
	r.messages = append(r.messages, Message{Warning, fmt.Sprintf(format, a...)})
}

func (r *run) say(format string, a ...any) {
	r.messages = append(r.messages, Message{Say, fmt.Sprintf(format, a...)})
}

func (r *run) convert() error {
	if err := r.readList(); err != nil {
		return err
	}
	// Step 1: the settings file. Step 2 reads AB_ENV_DIR in it.
	r.find("config", "keys", r.p.ConfigOld)
	if err := r.runTodo(); err != nil {
		return err
	}
	envDir, known := r.p.EnvDir, true
	switch {
	case r.p.EnvDirSet:
	case r.pending(r.p.ConfigOld):
		// Step 1 failed: the AB_ENV_DIR of the old file is not known.
		known = false
	case isFile(r.p.Config):
		// A file that cannot be read stops the start later, with its
		// error. Its AB_ENV_DIR is not known, so no directory is
		// converted now.
		envDir, known = r.settingsEnvDir()
	}
	// The bash code used "-" as the mark for "not known". Thus an
	// AB_ENV_DIR of "-" gives the same result as before.
	if !known || envDir == "-" {
		r.state.Partial = true
	} else {
		if envDir == "" {
			envDir = r.p.UserEnvDir
		}
		full, err := fullPath(envDir)
		if err != nil {
			return err
		}
		r.state.EnvDir = full
		r.find("config", "keys", oldFiles(envDir)...)
	}
	r.find("egress-group", "hosts", oldFiles(r.p.EgressDir)...)
	r.find("skill-source", "source", oldFiles(r.p.SkillsDir)...)
	r.find("pi-extension-source", "source", oldFiles(r.p.PiDir)...)
	return r.runTodo()
}

// settingsEnvDir gives the AB_ENV_DIR of the settings file. Not known
// when the file cannot be read.
func (r *run) settingsEnvDir() (string, bool) {
	recs, err := toml.Read(r.schema("config"), "config", r.p.Config)
	if err != nil {
		return "", false
	}
	dir := ""
	for _, rec := range recs {
		if rec.Type == "error" {
			return "", false
		}
		if rec.Key == "AB_ENV_DIR" {
			dir = rec.Text
		}
	}
	return dir, true
}

func (r *run) schema(kind string) string {
	return filepath.Join(r.p.SchemaDir, kind+".toml")
}

// readList reads the list. Bash read only the lines that end with a
// newline: a last line with no newline does not count.
func (r *run) readList() error {
	var err error
	r.state.Listed, err = ReadList(r.list)
	return err
}

// ListFile gives the path of the list in the directory of your files.
func ListFile(home string) string {
	return filepath.Join(home, "converted.list")
}

// ReadList reads the list file: each old file and its mark (Converted or
// Kept). A missing list is an empty list. As the read of bash, it reads
// only the lines that end with a newline, and drops each NUL byte.
func ReadList(list string) (map[string]string, error) {
	listed := map[string]string{}
	if !isFile(list) {
		return listed, nil
	}
	data, err := os.ReadFile(list)
	if err != nil {
		return nil, err
	}
	lines := strings.Split(strings.ReplaceAll(string(data), "\x00", ""), "\n")
	for _, line := range lines[:len(lines)-1] {
		if path, ok := strings.CutPrefix(line, "kept "); ok {
			listed[path] = Kept
		} else if line != "" {
			listed[line] = Converted
		}
	}
	return listed, nil
}

// Pending is true when the old file old is there and is not in listed
// (convert_pending, lib/convert.sh). Then a start must not use the shared
// file of the same name in its place.
func Pending(listed map[string]string, old string) bool {
	_, ok := listed[old]
	return isFile(old) && !ok
}

func (r *run) listed(old string) bool {
	_, ok := r.state.Listed[old]
	return ok
}

// pending is true when old is there and is not in the list.
func (r *run) pending(old string) bool {
	return isFile(old) && !r.listed(old)
}

// find adds each old file that is not in the list to the work. A
// converted old file that is newer than its TOML file gets a warning. That
// is a change after a rollback, and this version does not read it.
func (r *run) find(kind, form string, olds ...string) {
	for _, old := range olds {
		if !isFile(old) {
			continue
		}
		r.state.Found[old] = true
		newFile := tomlName(old)
		if !r.listed(old) {
			r.todo = append(r.todo, todo{kind, form, old})
		} else if r.state.Listed[old] == Converted && isFile(newFile) && newer(old, newFile) {
			r.warn("%s is newer than %s. agentbox reads only the TOML file: put your change there.", old, newFile)
		}
	}
}

// runTodo converts the files of the work under the lock, and names each
// file on stderr.
func (r *run) runTodo() error {
	if len(r.todo) == 0 {
		return nil
	}
	work := r.todo
	r.todo = nil
	if err := os.MkdirAll(r.p.Home, 0o777); err != nil {
		return err
	}
	lock, err := os.OpenFile(r.lock, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := flock(lock); err != nil {
		return fmt.Errorf("%s: %w", r.lock, err)
	}
	// Another process may have converted files while this one waited.
	if err := r.readList(); err != nil {
		return err
	}
	var done []string
	for _, t := range work {
		if r.listed(t.old) {
			continue
		}
		newFile := tomlName(t.old)
		if _, err := os.Stat(newFile); err == nil {
			// A TOML file that you wrote yourself stays as it is.
			done = append(done, fmt.Sprintf("%s: not converted, %s is there", t.old, newFile))
			if err := r.add(t.old, Kept); err != nil {
				return err
			}
		} else if r.convertFile(t.kind, t.form, t.old, newFile) {
			done = append(done, fmt.Sprintf("%s -> %s", t.old, filepath.Base(newFile)))
			if err := r.add(t.old, Converted); err != nil {
				return err
			}
		}
		if t.old == r.p.ABConfig && r.listed(t.old) {
			done = append(done, fmt.Sprintf("AB_CONFIG names %s: change it to %s.", t.old, newFile))
		}
	}
	if len(done) > 0 {
		r.say("agentbox: the conversion of your files to TOML. The old files stay. To remove them, use agentbox setup, item o.")
		r.say("Converted files:")
		for _, d := range done {
			r.say("  %s", d)
		}
		r.say("agentbox: %s lists the converted files. To convert a file again, remove its line from the list.", r.list)
	}
	return nil
}

// add writes old with its mark at the end of the list.
func (r *run) add(old, mark string) error {
	line := old + "\n"
	if mark == Kept {
		line = "kept " + line
	}
	f, err := os.OpenFile(r.list, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
	if err != nil {
		return err
	}
	if _, err := f.WriteString(line); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	r.state.Listed[old] = mark
	return nil
}

// convertFile writes newFile from old, and reads it back with the TOML
// reader. It returns false, with a warning that names the line, when old
// cannot be converted.
func (r *run) convertFile(kind, form, old, newFile string) bool {
	// A fixed name is safe under the lock.
	tmp := newFile + ".new"
	c, err := toml.ConvertOld(r.schema(kind), form, old)
	if err != nil {
		r.warn("%s: the conversion to TOML failed: agentbox internal toml-convert: %v", old, err)
		r.warn("agentbox did not convert %s to TOML, and does not read it. Correct it, and start again.", old)
		return false
	}
	if c.Failed {
		for _, m := range c.Messages {
			r.warn("%s", m)
		}
		r.warn("agentbox did not convert %s to TOML, and does not read it. Correct it, and start again.", old)
		return false
	}
	// The new file gets the mode of the old file before the read-back:
	// also a rejected file must not be readable by others. A file that
	// stayed from an earlier run goes first.
	os.Remove(tmp)
	if err := writeWithMode(tmp, c.Out, old); err != nil {
		os.Remove(tmp)
		r.warn("%s: the conversion to TOML failed: %v", old, err)
		r.warn("agentbox did not convert %s to TOML, and does not read it. Correct it, and start again.", old)
		return false
	}
	for _, m := range c.Messages {
		if m != "" {
			r.warn("%s", m)
		}
	}
	if !r.readBack(kind, tmp) {
		rejected := newFile + ".rejected"
		if err := os.Rename(tmp, rejected); err != nil {
			os.Remove(tmp)
		}
		r.warn("agentbox wrote %s from %s (the errors above name it %s), and cannot read it. This is a fault of agentbox: report it with both files.", rejected, old, tmp)
		return false
	}
	if err := os.Rename(tmp, newFile); err != nil {
		os.Remove(tmp)
		r.warn("%s: the conversion to TOML failed: %v", old, err)
		return false
	}
	return true
}

// readBack reads the new file with the TOML reader. Each error goes to
// stderr, as toml_load (lib/toml.sh) prints it.
func (r *run) readBack(kind, path string) bool {
	recs, err := toml.Read(r.schema(kind), kind, path)
	if err != nil {
		r.say("error: %s: the TOML reader failed: %v", path, err)
		return false
	}
	good := true
	for _, rec := range recs {
		if rec.Type != "error" {
			continue
		}
		good = false
		if rec.Line == 0 {
			r.say("%s: %s (%s)", path, rec.Text, rec.Key)
		} else {
			r.say("%s:%d: %s (%s)", path, rec.Line, rec.Text, rec.Key)
		}
	}
	return good
}

// oldFiles gives the files <dir>/*.conf as bash gives them: no name that
// starts with a dot, in the order of the names.
func oldFiles(dir string) []string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var names []string
	for _, e := range entries {
		name := e.Name()
		if strings.HasPrefix(name, ".") || !strings.HasSuffix(name, ".conf") {
			continue
		}
		names = append(names, name)
	}
	slices.Sort(names)
	// The directory as it is given, as in the glob of bash: the paths go
	// into the list and into the messages.
	out := make([]string, len(names))
	for i, name := range names {
		out[i] = dir + "/" + name
	}
	return out
}

// tomlName gives <name>.toml for the old file <name>.<ext>.
func tomlName(old string) string {
	if i := strings.LastIndexByte(old, '.'); i >= 0 {
		return old[:i] + ".toml"
	}
	return old + ".toml"
}

// isFile is the test -f of bash: a regular file, also through a link.
func isFile(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular()
}

// newer is the test -nt of bash: a is newer than b.
func newer(a, b string) bool {
	sa, errA := os.Stat(a)
	sb, errB := os.Stat(b)
	return errA == nil && errB == nil && sa.ModTime().After(sb.ModTime())
}

// writeWithMode writes data to the new file path, with mode 600 first,
// then with the mode bits of the file from. As chmod --reference in bash,
// a failure of the mode change does not stop the write.
func writeWithMode(path string, data []byte, from string) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_ = copyMode(from, path)
	if _, err := f.Write(data); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// copyMode gives the file to the mode bits of the file from, as chmod
// --reference.
func copyMode(from, to string) error {
	var st syscall.Stat_t
	if err := syscall.Stat(from, &st); err != nil {
		return err
	}
	return syscall.Chmod(to, st.Mode&0o7777)
}

func flock(f *os.File) error {
	for {
		err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX)
		if !errors.Is(err, syscall.EINTR) {
			return err
		}
	}
}

// fullPath runs "realpath -m", as old_files_place (lib/convert.sh) does.
// Thus the two paths agree: realpath follows each link, also a link to a
// missing path, before it applies "..".
func fullPath(path string) (string, error) {
	out, err := exec.Command("realpath", "-m", "--", path).Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && len(exit.Stderr) > 0 {
			return "", fmt.Errorf("realpath -m %s: %s", path, strings.TrimSpace(string(exit.Stderr)))
		}
		return "", fmt.Errorf("realpath -m %s: %w", path, err)
	}
	// As $(...) of bash: each new line at the end goes.
	return strings.TrimRight(string(out), "\n"), nil
}
