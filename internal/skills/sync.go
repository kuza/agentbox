// Package skills installs skills from git repositories on the host:
// "agentbox sync-skills" (Sync and Remove), and the skill Sources of a
// start (Sources, for skills_prepare in lib/skills.sh).
//
// Sync makes a new clone of the repository in a scratch directory, with
// hooks off, and keeps no clone. It finds each directory with a SKILL.md,
// at any depth, and copies it flat to <skills>/<name>, because Claude Code
// looks only one level deep. It puts a prefix on each name (the directory
// and the name of the frontmatter), and adds a note to each SKILL.md that
// tells the agent to use the names with the prefix. It records the sync in
// <skills>/.sources/<owner>__<repo>, as KEY=VALUE lines: the URL, the
// commit, the selection, the prefix, the subdir, the Source, the pin, and
// one SKILL= line for each installed skill. It never replaces a skill that
// it did not install from that repository.
package skills

import (
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/sources"
)

// nameRE is the rule for a skill name: it becomes a directory name here
// and in the box. Letters, digits, ".", "_" and "-", not "." first.
var nameRE = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9._-]*$`)

var prefixRE = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?$`)

// Options are the values of one sync. The environment variables of
// "agentbox sync-skills" give them.
type Options struct {
	// URL is the git URL of the repository, and Ref the branch, tag or
	// commit to check out (default: the default branch).
	URL, Ref string
	// Dir is the skills directory (AB_SKILLS_DIR).
	Dir string
	// Only has the names of the skills to install, as named in the
	// repository, separated by commas (SKILLS_ONLY). Empty: all.
	Only string
	// Subdir is the directory of the repository to look for skills in
	// (SKILLS_SUBDIR). Empty: all of it.
	Subdir string
	// Prefix is the prefix of the installed names (SKILLS_PREFIX), when
	// PrefixSet. Else the owner of the repository, in lower case.
	Prefix    string
	PrefixSet bool
	// Source is the name of the skill Source of this sync (SKILLS_SOURCE).
	Source string
	// Pin is the ref of the Source, recorded as a pin (SKILLS_PIN).
	Pin string
}

// slug gives <owner>__<repo> of the URL.
func (o Options) slug() string { return sources.RepoSlug(o.URL) }

// state gives the record file of the repository.
func (o Options) state() string { return o.Dir + "/.sources/" + o.slug() }

// installed gives the names that the repository installed, from its
// record.
func installed(state string) []string {
	var names []string
	for _, n := range sources.RecordValues(state, "SKILL") {
		if nameRE.MatchString(n) {
			names = append(names, n)
		}
	}
	return names
}

// usage is the message for a sync with no URL.
const usage = "usage: agentbox sync-skills [--remove] <git-url> [ref]"

// Remove removes the skills that the repository of o.URL installed, and
// its record. It gives the exit status.
func Remove(o Options, stdout, stderr io.Writer) int {
	if o.URL == "" {
		fmt.Fprintln(stderr, usage)
		return 1
	}
	state := o.state()
	for _, n := range installed(state) {
		if err := os.RemoveAll(o.Dir + "/" + n); err != nil {
			fmt.Fprintf(stderr, "error: %v\n", err)
			return 1
		}
		fmt.Fprintf(stdout, "removed  %s\n", n)
	}
	if err := os.Remove(state); err != nil && !errors.Is(err, os.ErrNotExist) {
		fmt.Fprintf(stderr, "error: %v\n", err)
		return 1
	}
	fmt.Fprintf(stdout, "done: removed the skills from %s\n", o.slug())
	return 0
}

// syncRun is one run of Sync.
type syncRun struct {
	o      Options
	kids   *children.Children
	stdout io.Writer
	stderr io.Writer
	slug   string
	// vendor is the real path of the clone.
	vendor string
}

func (s *syncRun) fail(format string, a ...any) int {
	fmt.Fprintf(s.stderr, format+"\n", a...)
	return 1
}

// rel gives path with no "<vendor>/" at its start.
func (s *syncRun) rel(path string) string {
	return strings.TrimPrefix(path, s.vendor+"/")
}

// Sync installs the skills of the repository o.URL into o.Dir, and gives
// the exit status. The messages of the install go to stdout, the errors to
// stderr.
func Sync(kids *children.Children, o Options, stdout, stderr io.Writer) int {
	s := &syncRun{o: o, kids: kids, stdout: stdout, stderr: stderr, slug: o.slug()}
	return s.run()
}

func (s *syncRun) run() int {
	o := s.o
	if o.URL == "" {
		return s.fail(usage)
	}
	owner, _, _ := strings.Cut(s.slug, "__")
	prefix := sources.ASCIILower(owner)
	if o.PrefixSet {
		prefix = o.Prefix
	}
	if prefix != "" && !prefixRE.MatchString(prefix) {
		return s.fail("error: SKILLS_PREFIX '%s' must be lowercase letters, digits and hyphens", prefix)
	}
	sep := ""
	if prefix != "" {
		sep = "-"
	}
	if err := os.MkdirAll(o.Dir+"/.sources", 0o777); err != nil {
		return s.fail("error: %v", err)
	}

	// 1. The fetch.
	scratch, err := os.MkdirTemp("", "tmp.")
	if err != nil {
		return s.fail("error: %v", err)
	}
	s.kids.CleanOnSignal(scratch)
	defer func() {
		os.RemoveAll(scratch)
		s.kids.NoCleanOnSignal(scratch)
	}()
	commit, err := sources.Clone(s.kids, s.stderr, o.URL, scratch+"/repo", o.Ref)
	if err != nil {
		return 1
	}
	// Its real path, as the path of the search is one: the messages cut
	// this prefix off.
	if s.vendor, err = sources.Realpath(scratch + "/repo"); err != nil {
		return s.fail("%v", err)
	}

	// 2. The skills.
	subdir, err := sources.Subdir(o.Subdir, "SKILLS_SUBDIR")
	if err != nil {
		return s.fail("%v", err)
	}
	search := s.vendor
	if subdir != "" {
		if !sources.IsDir(s.vendor + "/" + subdir) {
			return s.fail("error: %s has no directory '%s'", o.URL, subdir)
		}
		// Its real path, also through ".." or a link: it must stay in
		// the clone. find searches the real path, as it does not follow
		// a link at its start point.
		if search, err = sources.Realpath(s.vendor + "/" + subdir); err != nil {
			return s.fail("%v", err)
		}
		root, err := sources.Realpath(s.vendor)
		if err != nil {
			return s.fail("%v", err)
		}
		if search != root && !strings.HasPrefix(search, root+"/") {
			return s.fail("error: SKILLS_SUBDIR '%s' in %s leads out of the repository", subdir, o.URL)
		}
	}
	srcOf := map[string]string{}
	found, err := s.find(search, "-name", "SKILL.md", "-not", "-path", "*/.git/*", "-not", "-path", "*/node_modules/*", "-print0")
	if err != nil {
		return s.fail("error: %v", err)
	}
	for _, f := range strings.Split(found, "\x00") {
		if f == "" {
			continue
		}
		dir := filepath.Dir(f)
		name := filepath.Base(dir)
		if !nameRE.MatchString(name) {
			return s.fail("error: skill directory '%s' in %s: the name must be letters, digits, '.', '_' and '-'", s.rel(dir), s.slug)
		}
		if first, ok := srcOf[name]; ok {
			return s.fail("error: skill name '%s' appears twice in %s:\n  %s\n  %s", name, s.slug, s.rel(first), s.rel(dir))
		}
		srcOf[name] = dir
	}
	if len(srcOf) == 0 {
		where := ""
		if subdir != "" {
			where = " under " + subdir
		}
		return s.fail("error: no SKILL.md found in %s%s", o.URL, where)
	}

	// The selection.
	wanted := map[string]bool{}
	if o.Only != "" {
		line, _, _ := strings.Cut(o.Only, "\n")
		items := strings.Split(line, ",")
		if items[len(items)-1] == "" {
			// As "read -a" of bash: no empty field at the end.
			items = items[:len(items)-1]
		}
		for _, n := range items {
			n = strings.ReplaceAll(n, " ", "")
			if _, ok := srcOf[n]; !ok {
				return s.fail("error: '%s' is not a skill in %s", n, s.slug)
			}
			wanted[n] = true
		}
	} else {
		for n := range srcOf {
			wanted[n] = true
		}
	}
	names := slices.Sorted(maps.Keys(wanted))

	// Links are refused. The note goes into SKILL.md here on the host,
	// so a link out of the repository (SKILL.md -> ~/.ssh/id_ed25519)
	// would copy a host file into the skills that the agent reads.
	for _, n := range names {
		links, err := s.find(srcOf[n], "-type", "l")
		if err != nil {
			return s.fail("error: %v", err)
		}
		links = strings.TrimRight(links, "\n")
		if links != "" {
			return s.fail("error: skill '%s' in %s contains symlinks, which are not installed:\n  %s",
				n, s.slug, strings.ReplaceAll(links, s.vendor+"/", ""))
		}
	}

	// 3. The install.
	state := o.state()
	previously := map[string]bool{}
	previousOrder := installed(state)
	for _, n := range previousOrder {
		previously[n] = true
	}
	// The installed names have the prefix; the record has the installed
	// names.
	targetOf := map[string]string{}
	installing := map[string]bool{}
	for _, n := range names {
		targetOf[n] = prefix + sep + n
		installing[targetOf[n]] = true
	}
	// Never over a skill that this repository did not install.
	for _, n := range names {
		t := targetOf[n]
		if sources.Exists(o.Dir+"/"+t) && !previously[t] {
			return s.fail("error: %s/%s exists and was not installed from %s; not overwriting", o.Dir, t, s.slug)
		}
	}

	// The text of the skills keeps the names of the repository ("call
	// the Skill tool with "tdd"", "/code-review"). A change of the text
	// would be a guess: a bare name can also be something else. Instead,
	// each SKILL.md gets a note after its frontmatter with the installed
	// names, and the agent applies it.
	note := ""
	if prefix != "" {
		quoted := make([]string, len(names))
		for i, n := range names {
			quoted[i] = "`" + n + "`"
		}
		example := prefix + "-" + names[0]
		note = "> **Installed with a prefix.** Skills from this collection are installed as `" + prefix +
			"-<name>`. When this text names one of them without the prefix (" + strings.Join(quoted, ", ") +
			"), invoke `" + prefix + "-<name>` instead (`/" + example + "`, the Skill tool with `" + example +
			"`). Other skills and commands keep their names."
	}

	// Remove the skills that it installed before and that are not wanted
	// now, also the names from before a change of the prefix.
	for _, n := range previousOrder {
		if !installing[n] {
			if err := os.RemoveAll(o.Dir + "/" + n); err != nil {
				return s.fail("error: %v", err)
			}
			fmt.Fprintf(s.stdout, "removed  %s\n", n)
			// A name twice in the record goes one time.
			installing[n] = true
		}
	}

	var done []string
	for _, n := range names {
		t := targetOf[n]
		target := o.Dir + "/" + t
		if err := os.RemoveAll(target); err != nil {
			return s.fail("error: %v", err)
		}
		cp := s.kids.Command("cp", "-R", "--", srcOf[n], target)
		cp.Stdout = s.stdout
		cp.Stderr = s.stderr
		if err := s.kids.Run(cp); err != nil {
			return 1
		}
		if prefix != "" {
			if err := prefixSkill(target, t, note); err != nil {
				return s.fail("error: %v", err)
			}
		}
		done = append(done, t)
		fmt.Fprintf(s.stdout, "install  %s  (%s)\n", t, s.rel(srcOf[n]))
	}

	var rec strings.Builder
	fmt.Fprintf(&rec, "URL=%s\nCOMMIT=%s\nSKILLS_ONLY=%s\nSKILLS_PREFIX=%s\nSKILLS_SUBDIR=%s\nSOURCE=%s\nREF=%s\n",
		o.URL, commit, o.Only, prefix, subdir, o.Source, o.Pin)
	for _, t := range done {
		fmt.Fprintf(&rec, "SKILL=%s\n", t)
	}
	if err := writeReplace(state, rec.String()); err != nil {
		return s.fail("error: %v", err)
	}

	fmt.Fprintf(s.stdout, "done: %d skills from %s @ %s -> %s\n", len(names), s.slug, commit[:min(7, len(commit))], o.Dir)
	shown := prefix
	if shown == "" {
		shown = "<name>"
	}
	fmt.Fprintf(s.stdout, "Read what you installed before you use it: %s/%s%s*\n", o.Dir, shown, sep)
	return 0
}

// find runs find(1) with the arguments, and gives its output. Its errors
// go to stderr, and its exit status does not count, as in the bash code.
func (s *syncRun) find(args ...string) (string, error) {
	cmd := s.kids.Command("find", args...)
	cmd.Stderr = s.stderr
	out, err := s.kids.Output(cmd)
	var exit interface{ ExitCode() int }
	if err != nil && !errors.As(err, &exit) {
		return "", err
	}
	return string(out), nil
}

var fenceRE = regexp.MustCompile(`^---[ \t\v\f\r]*$`)

// prefixSkill gives the frontmatter of <dir>/SKILL.md the installed name,
// and puts the note after the frontmatter. As the awk program of the bash
// code, each line ends with a newline after the change.
func prefixSkill(dir, name, note string) error {
	path := dir + "/SKILL.md"
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	text := string(data)
	text = strings.TrimSuffix(text, "\n")
	var b strings.Builder
	if len(data) > 0 {
		fm := false
		for i, line := range strings.Split(text, "\n") {
			switch {
			case i == 0 && fenceRE.MatchString(line):
				fm = true
				b.WriteString(line + "\n")
			case fm && fenceRE.MatchString(line):
				fm = false
				b.WriteString(line + "\n\n" + note + "\n")
			case fm && strings.HasPrefix(line, "name:"):
				b.WriteString("name: " + name + "\n")
			default:
				b.WriteString(line + "\n")
			}
		}
	}
	return writeReplace(path, b.String())
}

// writeReplace writes data to <path>.tmp, then moves it to path.
func writeReplace(path, data string) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(data), 0o666); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
