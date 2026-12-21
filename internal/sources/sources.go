// Package sources has the parts that the Egress groups, the skill Sources
// and the pi extension Sources share: the find of a description file, its
// read, the records of an install (KEY=VALUE lines), and the clone of a
// git repository on the host.
//
// The rules are the rules of the bash code of v0.7.0: convert_toml_find
// (lib/convert.sh, removed), source_load (lib/skills.sh, removed), and
// git_source_clone (removed) and git_source_subdir (lib/git-source.sh).
// The messages are the same.
package sources

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/oldfiles"
	"github.com/kuza/agentbox/internal/toml"
)

// NameRE is the rule for the names of Modules, Egress groups, skill
// Sources and pi extension Sources (AB_NAME_RE, lib/paths.sh).
var NameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)

// Home gives the directory of your files (AB_HOME_DIR, lib/paths.sh). An
// empty variable counts as not set.
func Home() string {
	if h := os.Getenv("AB_HOME"); h != "" {
		return h
	}
	config := os.Getenv("XDG_CONFIG_HOME")
	if config == "" {
		config = os.Getenv("HOME") + "/.config"
	}
	return config + "/agentbox"
}

// SplitList splits a list Setting as "for name in ${list//,/ }" of bash:
// at commas, spaces, tabs and new lines.
func SplitList(list string) []string {
	return strings.FieldsFunc(list, func(r rune) bool {
		return r == ',' || r == ' ' || r == '\t' || r == '\n'
	})
}

// Finder finds the description file of a name. Listed is the list of the
// converted old files (oldfiles.ReadList).
type Finder struct {
	Listed   map[string]string
	ListFile string
	Stderr   io.Writer
}

// NewFinder reads the list of the converted old files in the directory
// home.
func NewFinder(home string, stderr io.Writer) (*Finder, error) {
	list := oldfiles.ListFile(home)
	listed, err := oldfiles.ReadList(list)
	if err != nil {
		return nil, err
	}
	return &Finder{Listed: listed, ListFile: list, Stderr: stderr}, nil
}

// The results of Find.
const (
	Found = iota
	// Missing: no directory has the file.
	Missing
	// Pending: your old file <name>.conf is there and is not converted.
	// Then the shared file of that name does not count.
	Pending
)

// Find gives the first <dir>/<name>.toml (convert_toml_find). The first
// directory is yours. When your old file is not converted, Find gives its
// path and Pending.
func (f *Finder) Find(name string, dirs ...string) (string, int) {
	if len(dirs) > 0 {
		old := dirs[0] + "/" + name + ".conf"
		if oldfiles.Pending(f.Listed, old) {
			return old, Pending
		}
	}
	for _, d := range dirs {
		p := d + "/" + name + ".toml"
		if IsFile(p) {
			return p, Found
		}
	}
	return "", Missing
}

// WhyMissing says why a TOML file is not there when its old file was
// converted (convert_why_missing of v0.7.0): you removed the TOML file.
func (f *Finder) WhyMissing(old string) {
	if _, ok := f.Listed[old]; ok && IsFile(old) {
		fmt.Fprintf(f.Stderr, "  %s was converted before. To convert it again, remove its line from %s.\n", old, f.ListFile)
	}
}

// File is a description file that Read read.
type File struct {
	Path string
	// Values has the value of each key for bash: a list as its items
	// joined with a space.
	Values map[string]string
	// Lines has the line of each key.
	Lines map[string]int
}

// Has is true when the file has the key, also with an empty value.
func (f *File) Has(key string) bool {
	_, ok := f.Values[key]
	return ok
}

// Read reads the file path of the kind, as toml_load (lib/toml.sh) does.
// A bad file gives false, with the reasons on stderr.
func Read(schemaDir, kind, path string, stderr io.Writer) (*File, bool) {
	if _, err := os.ReadFile(path); err != nil {
		fmt.Fprintf(stderr, "error: cannot read %s\n", path)
		return nil, false
	}
	recs, err := toml.Read(filepath.Join(schemaDir, kind+".toml"), kind, path)
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal toml-read: %v\n", err)
		fmt.Fprintf(stderr, "error: %s: the TOML reader failed\n", path)
		return nil, false
	}
	f := &File{Path: path, Values: map[string]string{}, Lines: map[string]int{}}
	bad := false
	for _, r := range recs {
		switch r.Type {
		case "value":
			f.Values[r.Key] = r.Text
			f.Lines[r.Key] = r.Line
		case "error":
			bad = true
			at := path + ":" + strconv.Itoa(r.Line)
			if r.Line == 0 {
				at = path
			}
			fmt.Fprintf(stderr, "%s: %s (%s)\n", at, r.Text, r.Key)
		}
	}
	return f, !bad
}

// Source names the kind of a Source for Load and its messages.
type Source struct {
	// Setting is the list Setting: AB_SKILLS or AB_PI_EXTENSIONS.
	Setting string
	// What is the name of the kind in messages: "skill source".
	What string
	// Kind is the kind of the TOML schema: skill-source.
	Kind string
	// SchemaDir is the directory of the schemas (lib/toml-schema).
	SchemaDir string
	// Dirs are the directories of the files: yours, then the shared one.
	Dirs []string
}

// Load reads the Source name (source_load of v0.7.0). The name must
// be valid, and the url must not be empty. Otherwise it says why on
// stderr and gives false: the caller stops the start.
func (f *Finder) Load(s Source, name string) (*File, bool) {
	if !NameRE.MatchString(name) {
		fmt.Fprintf(f.Stderr, "error: %s: invalid source name '%s'\n", s.Setting, name)
		return nil, false
	}
	path, found := f.Find(name, s.Dirs...)
	switch found {
	case Pending:
		fmt.Fprintf(f.Stderr, "error: %s: %s was not converted to TOML (see the warning above)."+
			" agentbox does not use the shared %s of that name in its place.\n", s.Setting, path, s.What)
		return nil, false
	case Missing:
		fmt.Fprintf(f.Stderr, "error: %s: no %s '%s' (looked for %s/%s.toml and %s/%s.toml)\n",
			s.Setting, s.What, name, s.Dirs[0], name, filepath.Base(s.Dirs[1]), name)
		f.WhyMissing(s.Dirs[0] + "/" + name + ".conf")
		return nil, false
	}
	file, ok := Read(s.SchemaDir, s.Kind, path, f.Stderr)
	if !ok {
		return nil, false
	}
	if file.Values["url"] == "" {
		fmt.Fprintf(f.Stderr, "%s:%d: 'url' is empty\n", path, file.Lines["url"])
		return nil, false
	}
	return file, true
}

// RecordValue gives the value of the last line KEY=VALUE of the record
// file, or "" (source_value, lib/skills.sh). The records are data: they
// are never run.
func RecordValue(file, key string) string {
	data, err := os.ReadFile(file)
	if err != nil {
		return ""
	}
	value := ""
	for _, line := range strings.Split(string(data), "\n") {
		if v, ok := strings.CutPrefix(line, key+"="); ok {
			value = v
		}
	}
	// As $(...) of bash: no NUL byte.
	return strings.ReplaceAll(value, "\x00", "")
}

// RecordValues gives the value of each line KEY=VALUE of the record file
// that ends with a newline, in the order of the file. A last line with no
// newline does not count, as with "sed | while read" of bash.
func RecordValues(file, key string) []string {
	data, err := os.ReadFile(file)
	if err != nil {
		return nil
	}
	lines := strings.Split(strings.ReplaceAll(string(data), "\x00", ""), "\n")
	var values []string
	for _, line := range lines[:len(lines)-1] {
		if v, ok := strings.CutPrefix(line, key+"="); ok {
			values = append(values, v)
		}
	}
	return values
}

var (
	slugEnd  = regexp.MustCompile(`(\.git)?/*$`)
	slugPath = regexp.MustCompile(`^.*[:/]([^/:]+)/([^/]+)$`)
)

// RepoSlug gives <owner>__<repo> of a git URL, as sync-skills.sh computed
// it: https://github.com/owner/repo(.git) or git@github.com:owner/repo.
func RepoSlug(url string) string {
	if loc := slugEnd.FindStringIndex(url); loc != nil {
		url = url[:loc[0]] + url[loc[1]:]
	}
	if m := slugPath.FindStringSubmatch(url); m != nil {
		return m[1] + "__" + m[2]
	}
	return url
}

// SortedList gives the items of a list (separated by commas or spaces),
// sorted, and joined with commas. The order is the byte order.
func SortedList(list string) string {
	items := strings.FieldsFunc(list, func(r rune) bool { return r == ',' || r == ' ' })
	slices.Sort(items)
	return strings.Join(items, ",")
}

var plainPath = regexp.MustCompile(`^[A-Za-z0-9._/-]+$`)
var onlySlashes = regexp.MustCompile(`^/+$`)

// Subdir gives the normal form of a subdir of a skill Source
// (git_source_subdir, lib/git-source.sh): no "/" at the start or at the
// end, no empty part and no "." part, and empty for the whole repository.
// label names the value in the message of an error.
func Subdir(value, label string) (string, error) {
	if value == "" {
		return "", nil
	}
	if !plainPath.MatchString(value) || onlySlashes.MatchString(value) {
		return "", fmt.Errorf("error: %s '%s' must be a plain path in the repository", label, value)
	}
	if strings.Contains("/"+value+"/", "/../") {
		return "", fmt.Errorf("error: %s '%s' must not have a '..' part", label, value)
	}
	var parts []string
	for _, p := range strings.Split(value, "/") {
		if p != "" && p != "." {
			parts = append(parts, p)
		}
	}
	return strings.Join(parts, "/"), nil
}

// Realpath runs "realpath -- path", as the bash code did.
func Realpath(path string) (string, error) {
	out, err := exec.Command("realpath", "--", path).Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && len(exit.Stderr) > 0 {
			return "", errors.New(strings.TrimSpace(string(exit.Stderr)))
		}
		return "", fmt.Errorf("realpath %s: %w", path, err)
	}
	// As $(...) of bash: each new line at the end goes.
	return strings.TrimRight(string(out), "\n"), nil
}

// ErrClone is a failed clone. The reason is on stderr.
var ErrClone = errors.New("the clone failed")

// Clone clones url into the new directory dir and checks out ref: a
// branch, a tag or a commit (git_source_clone of v0.7.0). Without
// ref, the default branch of the remote. It gives the commit.
//
// The clone is new, with hooks off, and git runs outside any repository,
// so no local git config or hooks apply. A URL or a ref that starts with
// "-" is refused: git would read it as an option. A local path relative
// to the working directory works.
func Clone(kids *children.Children, stderr io.Writer, url, dir, ref string) (string, error) {
	if strings.HasPrefix(url, "-") || strings.HasPrefix(ref, "-") {
		fmt.Fprintf(stderr, "error: a URL or REF must not start with '-': '%s' '%s'\n", url, ref)
		return "", ErrClone
	}
	if _, err := os.Stat(url); err == nil {
		// In a $(...) of bash with no set -e: a failure gives "".
		url, _ = Realpath(url)
	}
	clone := kids.Command("git", "-c", "core.hooksPath=/dev/null", "clone", "--quiet", "--", url, dir)
	clone.Dir = "/"
	clone.Stderr = stderr
	if _, err := kids.Output(clone); err != nil {
		return "", ErrClone
	}
	if ref == "" {
		head := kids.Command("git", "-C", dir, "symbolic-ref", "--short", "refs/remotes/origin/HEAD")
		head.Stderr = stderr
		out, _ := kids.Output(head)
		lines := strings.Split(string(out), "\n")
		for i, l := range lines {
			lines[i] = strings.TrimPrefix(l, "origin/")
		}
		ref = "origin/" + strings.TrimRight(strings.Join(lines, "\n"), "\n")
	}
	// A branch is only origin/<branch> in a new clone: try that first,
	// then the ref as it is (a tag or a commit).
	commit := ""
	for _, r := range []string{"origin/" + ref, ref} {
		parse := kids.Command("git", "-C", dir, "rev-parse", "--verify", "--quiet", r+"^{commit}")
		parse.Stderr = stderr
		out, err := kids.Output(parse)
		if err == nil {
			commit = strings.TrimRight(string(out), "\n")
			break
		}
	}
	if commit == "" {
		fmt.Fprintf(stderr, "error: %s has no branch, tag or commit '%s'\n", url, ref)
		return "", ErrClone
	}
	checkout := kids.Command("git", "-C", dir, "-c", "core.hooksPath=/dev/null", "-c", "advice.detachedHead=false",
		"checkout", "--quiet", "--detach", commit)
	checkout.Stderr = stderr
	if _, err := kids.Output(checkout); err != nil {
		return "", ErrClone
	}
	return commit, nil
}

// Warner gives a warning of a start: on stderr, and in the file of the
// warnings of the start (ab_warn, lib/config.sh). An empty File is no
// file.
type Warner struct {
	Stderr io.Writer
	File   string
}

// Warn writes the warning.
func (w Warner) Warn(format string, a ...any) {
	msg := fmt.Sprintf(format, a...)
	fmt.Fprintf(w.Stderr, "agentbox: warning: %s\n", msg)
	if w.File == "" {
		return
	}
	f, err := os.OpenFile(w.File, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
	if err != nil {
		fmt.Fprintf(w.Stderr, "agentbox: %v\n", err)
		return
	}
	fmt.Fprintln(f, msg)
	f.Close()
}

// IsFile is the test -f of bash: a regular file, also through a link.
func IsFile(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular()
}

// IsDir is the test -d of bash: a directory, also through a link.
func IsDir(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.IsDir()
}

// Exists is the test -e of bash: the path or the target of its link is
// there.
func Exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// ASCIILower changes only the ASCII letters A-Z to a-z, as bash and tr in
// the C locale. strings.ToLower changes more letters: for example, it
// changes the Kelvin sign U+212A to "k".
func ASCIILower(s string) string {
	b := []byte(s)
	for i, c := range b {
		if 'A' <= c && c <= 'Z' {
			b[i] = c + 'a' - 'A'
		}
	}
	return string(b)
}
