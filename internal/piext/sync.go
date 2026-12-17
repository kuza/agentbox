// Package piext installs pi extensions from git repositories on the host:
// "agentbox sync-pi-extension" (Sync and Remove), and the pi extension
// Sources of a start of pi (Sources, for pi_extensions_sources in
// lib/pi-extensions.sh).
//
// Sync makes a new clone of the repository in a scratch directory, with
// hooks off, and keeps no clone. It checks that the repository is a pi
// extension: a package.json with "pi.extensions", or an index.ts or
// index.js at the top. It refuses links. When package.json has
// dependencies, it installs them from package-lock.json with npm ci,
// with no scripts, and only from the npm registry. It copies the result
// next to the extensions directory, then moves it to
// <home>/pi-extensions/<name> in one step. It records the URL, the commit,
// the pin and the Source mark in <home>/pi-extensions.sources/<name>.
//
// It never replaces a directory that it did not install: a directory
// with no record and with no mark file .agentbox-source.
package piext

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/sources"
)

// mark is the mark file in each extension that Sync installs, written
// before the move: a directory with it is from Sync, also when Sync
// stopped before the record. Its first line is the name, so a copy under
// another name is not from Sync. It has SOURCE=1 when a start installed
// it, as the record has.
const mark = ".agentbox-source"

// Options are the values of one sync. The arguments and the environment
// variables of "agentbox sync-pi-extension" give them.
type Options struct {
	// Name is the name of the extension, URL the git URL of the
	// repository, and Ref the branch, tag or commit to check out
	// (default: the default branch).
	Name, URL, Ref string
	// Home is the directory of your files (AB_HOME_DIR).
	Home string
	// Pin is the ref of the Source, recorded as a pin
	// (AB_PI_EXTENSIONS_PIN).
	Pin string
	// Source is "1" when a start installs a Source of AB_PI_EXTENSIONS
	// (AB_PI_EXTENSIONS_SOURCE). A start removes only such extensions.
	Source string
}

func extDir(home string) string { return home + "/pi-extensions" }
func recDir(home string) string { return home + "/pi-extensions.sources" }

// firstLine gives the first line of the file, as $(head -n1 file) of bash,
// or "".
func firstLine(path string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	line, _, _ := strings.Cut(string(data), "\n")
	return strings.ReplaceAll(line, "\x00", "")
}

// ours is true when <home>/pi-extensions/<name> has the mark for that
// name.
func ours(home, name string) bool {
	return firstLine(extDir(home)+"/"+name+"/"+mark) == name
}

// Remove removes the extension name and its record, when Sync installed
// it. It gives the exit status.
func Remove(home, name string, stdout, stderr io.Writer) int {
	if !sources.NameRE.MatchString(name) {
		fmt.Fprintf(stderr, "error: invalid name '%s'\n", name)
		return 2
	}
	rec := recDir(home) + "/" + name
	if sources.IsFile(rec) || ours(home, name) {
		if err := os.RemoveAll(extDir(home) + "/" + name); err != nil {
			fmt.Fprintf(stderr, "error: %v\n", err)
			return 1
		}
		if err := os.Remove(rec); err != nil && !errors.Is(err, os.ErrNotExist) {
			fmt.Fprintf(stderr, "error: %v\n", err)
			return 1
		}
		fmt.Fprintf(stdout, "removed  pi extension %s\n", name)
	}
	return 0
}

// syncRun is one run of Sync.
type syncRun struct {
	o      Options
	kids   *children.Children
	stdout io.Writer
	stderr io.Writer
}

func (s *syncRun) fail(format string, a ...any) int {
	fmt.Fprintf(s.stderr, format+"\n", a...)
	return 1
}

// Sync installs the extension o.Name from o.URL, and gives the exit
// status. The messages of the install go to stdout, the errors and the
// output of npm to stderr.
func Sync(kids *children.Children, o Options, stdout, stderr io.Writer) int {
	s := &syncRun{o: o, kids: kids, stdout: stdout, stderr: stderr}
	return s.run()
}

func (s *syncRun) run() int {
	o := s.o
	if !sources.NameRE.MatchString(o.Name) {
		fmt.Fprintf(s.stderr, "error: invalid name '%s' (a-z, 0-9 and -)\n", o.Name)
		return 2
	}
	ext := extDir(o.Home)
	recs := recDir(o.Home)
	dest := ext + "/" + o.Name
	if sources.Exists(dest) && !sources.IsFile(recs+"/"+o.Name) && !ours(o.Home, o.Name) {
		return s.fail("error: %s exists and was not installed by agentbox; not replacing it", dest)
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
	src := scratch + "/repo"
	commit, err := sources.Clone(s.kids, s.stderr, o.URL, src, o.Ref)
	if err != nil {
		return 1
	}
	if err := os.RemoveAll(src + "/.git"); err != nil {
		return s.fail("error: %v", err)
	}

	// 2. The checks.
	find := s.kids.Command("find", src, "-type", "l")
	find.Stderr = s.stderr
	out, err := s.kids.Output(find)
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		return s.fail("error: %v", err)
	}
	if links := strings.TrimRight(string(out), "\n"); links != "" {
		fmt.Fprintf(s.stderr, "error: %s contains symlinks, which are not installed:\n", o.URL)
		for _, l := range strings.Split(strings.ReplaceAll(links, src+"/", ""), "\n") {
			fmt.Fprintf(s.stderr, "  %s\n", l)
		}
		return 1
	}
	// With Node.js, package.json is read as JSON; without, as text: the
	// host needs Node.js only for an extension with dependencies.
	pkg := src + "/package.json"
	_, nodeErr := exec.LookPath("node")
	hasNode := nodeErr == nil
	manifest := false
	if sources.IsFile(pkg) {
		if hasNode {
			node := s.kids.Command("node", "-e", `const p = require(process.argv[1]); process.exit(p.pi && Array.isArray(p.pi.extensions) && p.pi.extensions.length ? 0 : 1)`, pkg)
			manifest = s.kids.Run(node) == nil
		} else if grep(pkg, piRE) && grep(pkg, extensionsRE) {
			manifest = true
		}
	}
	if !manifest && !sources.IsFile(src+"/index.ts") && !sources.IsFile(src+"/index.js") {
		return s.fail(`error: %s is not a pi extension: no package.json with "pi.extensions", no index.ts or index.js`, o.URL)
	}

	// 3. The dependencies.
	deps := 0
	if sources.IsFile(pkg) && grep(pkg, depsRE) && !grep(pkg, noDepsRE) {
		deps = 1
		if hasNode {
			node := s.kids.Command("node", "-e", `const p = require(process.argv[1]); console.log(Object.keys(p.dependencies || {}).length)`, pkg)
			out, err := s.kids.Output(node)
			if err != nil {
				return s.fail("error: %s: package.json cannot be read", o.URL)
			}
			deps, err = strconv.Atoi(strings.TrimSpace(string(out)))
			if err != nil {
				return s.fail("error: %s: package.json cannot be read", o.URL)
			}
		}
	}
	if deps > 0 {
		if !sources.IsFile(src + "/package-lock.json") {
			return s.fail("error: %s has dependencies but no package-lock.json: the packages would not be pinned", o.URL)
		}
		if _, err := exec.LookPath("npm"); err != nil {
			return s.fail("error: %s has dependencies; installing them needs npm on the host", o.URL)
		}
		// npm ci --ignore-scripts still runs the scripts of a git
		// dependency (npm prepares it with "npm install"), on the host.
		// Thus each package must come from the npm registry: no git,
		// file, link or other URL.
		if why, ok := s.lockFromRegistry(src + "/package-lock.json"); !ok {
			return s.fail("error: %s: package-lock.json: %s", o.URL, why)
		}
		// Its own npm settings (registry, scripts) do not apply.
		if err := os.Remove(src + "/.npmrc"); err != nil && !errors.Is(err, os.ErrNotExist) {
			return s.fail("error: %v", err)
		}
		fmt.Fprintf(s.stderr, "agentbox: installing the dependencies of pi extension %s (npm ci)\n", o.Name)
		npm := s.kids.Command("npm", "ci", "--omit=dev", "--omit=peer", "--ignore-scripts", "--no-bin-links", "--no-audit", "--no-fund")
		npm.Dir = src
		npm.Stdout = s.stderr
		npm.Stderr = s.stderr
		if err := s.kids.Run(npm); err != nil {
			if errors.As(err, &exit) && exit.ExitCode() > 0 {
				return exit.ExitCode()
			}
			return 1
		}
	}

	// 4. The install. The copy is next to the mounted directory, on the
	// same file system, under a name of its own. Then it moves into
	// place: a session that starts meanwhile does not see a part of it.
	for _, d := range []string{ext, recs} {
		if err := os.MkdirAll(d, 0o777); err != nil {
			return s.fail("error: %v", err)
		}
	}
	stage, err := os.MkdirTemp(o.Home, ".pi-extension-"+o.Name+".")
	if err != nil {
		return s.fail("error: %v", err)
	}
	s.kids.CleanOnSignal(stage)
	defer func() {
		if stage != "" {
			os.RemoveAll(stage)
			s.kids.NoCleanOnSignal(stage)
		}
	}()
	if !s.command("cp", "-R", "--", src+"/.", stage+"/") {
		return 1
	}
	if err := os.WriteFile(stage+"/"+mark, []byte(o.Name+"\nSOURCE="+o.Source+"\n"), 0o666); err != nil {
		return s.fail("error: %v", err)
	}
	if err := os.Chmod(stage, 0o755); err != nil {
		return s.fail("error: %v", err)
	}
	// The old one goes aside first, then the new one moves in: mv -T
	// fails rather than put the stage inside a directory that another
	// start made.
	old := ""
	if sources.Exists(dest) {
		if old, err = os.MkdirTemp(o.Home, ".pi-extension-"+o.Name+".old."); err != nil {
			return s.fail("error: %v", err)
		}
		if !s.command("mv", "-T", "--", dest, old) {
			return 1
		}
	}
	if !s.command("mv", "-T", "--", stage, dest) {
		if old != "" {
			s.command("mv", "-T", "--", old, dest)
		}
		return s.fail("error: could not move pi extension %s into place", o.Name)
	}
	s.kids.NoCleanOnSignal(stage)
	stage = ""
	if old != "" {
		if err := os.RemoveAll(old); err != nil {
			return s.fail("error: %v", err)
		}
	}
	rec := fmt.Sprintf("URL=%s\nCOMMIT=%s\nREF=%s\nSOURCE=%s\n", o.URL, commit, o.Pin, o.Source)
	tmp := recs + "/" + o.Name + ".tmp"
	if err := os.WriteFile(tmp, []byte(rec), 0o666); err != nil {
		return s.fail("error: %v", err)
	}
	if err := os.Rename(tmp, recs+"/"+o.Name); err != nil {
		return s.fail("error: %v", err)
	}

	fmt.Fprintf(s.stdout, "done: pi extension %s @ %s -> %s\n", o.Name, commit[:min(7, len(commit))], dest)
	fmt.Fprintln(s.stdout, "Read what you installed before you use it: pi runs it in the box.")
	return 0
}

// command runs a program with the stdout and stderr of the sync, and is
// true when it worked.
func (s *syncRun) command(name string, args ...string) bool {
	cmd := s.kids.Command(name, args...)
	cmd.Stdout = s.stdout
	cmd.Stderr = s.stderr
	return s.kids.Run(cmd) == nil
}

// lockFromRegistry checks with Node.js that each package of the lock file
// comes from the npm registry. It gives the reason when one does not.
func (s *syncRun) lockFromRegistry(lock string) (string, bool) {
	const script = `
      const l = require(process.argv[1]);
      if (!(l.lockfileVersion >= 2) || !l.packages) { console.log("lockfileVersion 2 or newer is needed"); process.exit(1); }
      for (const [p, e] of Object.entries(l.packages)) {
        if (p === "" || e.inBundle) continue;
        if (e.link) { console.log(p + " is a link"); process.exit(1); }
        if (typeof e.resolved !== "string" || !e.resolved.startsWith("https://registry.npmjs.org/")) {
          console.log(p + " is not from the npm registry: " + (e.resolved || "no resolved URL")); process.exit(1);
        }
      }`
	if _, err := exec.LookPath("node"); err != nil {
		return "node: command not found", false
	}
	node := s.kids.Command("node", "-e", script, lock)
	var out strings.Builder
	node.Stdout = &out
	node.Stderr = &out
	if err := s.kids.Run(node); err != nil {
		return strings.TrimRight(out.String(), "\n"), false
	}
	return "", true
}

// The patterns of grep in package.json. [[:space:]] of grep does not
// match a new line, as grep reads one line at a time.
var (
	piRE         = regexp.MustCompile(`"pi"`)
	extensionsRE = regexp.MustCompile(`"extensions"[ \t\v\f\r]*:`)
	depsRE       = regexp.MustCompile(`"dependencies"[ \t\v\f\r]*:`)
	noDepsRE     = regexp.MustCompile(`"dependencies"[ \t\v\f\r]*:[ \t\v\f\r]*\{[ \t\v\f\r]*\}`)
)

// grep is true when a line of the file matches re.
func grep(path string, re *regexp.Regexp) bool {
	data, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(data), "\n") {
		if re.MatchString(line) {
			return true
		}
	}
	return false
}
