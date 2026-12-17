package piext

import (
	"fmt"
	"io"
	"os"
	"slices"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/sources"
)

// Start has the places and the Settings of the pi extension Sources of a
// start of pi.
type Start struct {
	// SchemaDir is the directory of the schemas (lib/toml-schema).
	SchemaDir string
	// Home is the directory of your files.
	Home string
	// UserDir is your directory of pi extension Sources
	// (pi-extensions.local.d), and SharedDir the shared one
	// (pi-extensions.d).
	UserDir, SharedDir string
	// SkillsUserDir and SkillsSharedDir are the directories of the skill
	// Sources.
	SkillsUserDir, SkillsSharedDir string
	// List is the list of the enabled Sources (AB_PI_EXTENSIONS), and
	// Skills the list of the enabled skill Sources (AB_SKILLS).
	List, Skills string
	// Warn gives the warnings of the start.
	Warn sources.Warner
	// Stderr gets the messages, also the output of each sync.
	Stderr io.Writer
}

// Sources installs an enabled Source that is missing, installs again a
// Source whose url or ref changed, and removes a Source that you disabled
// (pi_extensions_sources, lib/pi-extensions.sh). It compares with the
// record of the extension. It removes only the extensions that a start
// installed (SOURCE=1 in the record, or in the mark when there is no
// record). An extension that you copied into pi-extensions/, or that you
// installed with "agentbox sync-pi-extension", stays.
//
// A bad Source stops the start: Sources gives false, with the reason on
// stderr. A failed install gives a warning, and the start goes on with
// what is installed.
func Sources(kids *children.Children, st Start) bool {
	finder, err := sources.NewFinder(st.Home, st.Stderr)
	if err != nil {
		fmt.Fprintf(st.Stderr, "error: %v\n", err)
		return false
	}
	kind := sources.Source{
		Setting: "AB_PI_EXTENSIONS", What: "pi extension source", Kind: "pi-extension-source",
		SchemaDir: st.SchemaDir, Dirs: []string{st.UserDir, st.SharedDir},
	}
	ext := extDir(st.Home)
	recs := recDir(st.Home)
	enabled := map[string]bool{}
	for _, name := range sources.SplitList(st.List) {
		desc, ok := finder.Load(kind, name)
		if !ok {
			return false
		}
		url := desc.Values["url"]
		ref := desc.Values["ref"]
		enabled[name] = true
		// An extension that needs the skills of a skill Source
		// (needs_skills): its commands fail without them, the rest
		// works. A plain message, not a warning that asks before each
		// session.
		for _, need := range strings.FieldsFunc(desc.Values["needs_skills"], func(r rune) bool {
			return r == ' ' || r == '\t' || r == '\n'
		}) {
			if !skillsEnabled(finder, st, need) {
				fmt.Fprintf(st.Stderr, "agentbox: pi extension '%s' uses the skill source '%s';"+
					" without it in AB_SKILLS, its skill commands fail\n", name, need)
			}
		}
		rec := recs + "/" + name
		want := [3]string{url, ref, "1"}
		var have [3]string
		if sources.IsFile(rec) {
			have = [3]string{sources.RecordValue(rec, "URL"), sources.RecordValue(rec, "REF"), sources.RecordValue(rec, "SOURCE")}
		}
		// Also when its directory is gone (removed by hand, a failed
		// install).
		if want == have && sources.IsDir(ext+"/"+name) {
			continue
		}
		at := ""
		if ref != "" {
			at = " at " + ref
		}
		fmt.Fprintf(st.Stderr, "agentbox: installing pi extension '%s' (%s%s)\n", name, url, at)
		o := Options{Name: name, URL: url, Ref: ref, Home: st.Home, Pin: ref, Source: "1"}
		if Sync(kids, o, st.Stderr, st.Stderr) != 0 {
			st.Warn.Warn("could not install pi extension '%s'; continuing with what is installed", name)
		}
	}

	// Installed by a start, disabled now: by its record, or by its mark
	// when the install stopped before the record.
	seen := map[string]bool{}
	for _, name := range slices.Concat(entries(recs, false), entries(ext, true)) {
		if !sources.NameRE.MatchString(name) || enabled[name] || seen[name] {
			continue
		}
		seen[name] = true
		if !byStart(st.Home, name) {
			continue
		}
		fmt.Fprintf(st.Stderr, "agentbox: removing pi extension '%s', no longer in AB_PI_EXTENSIONS\n", name)
		if Remove(st.Home, name, st.Stderr, st.Stderr) != 0 {
			st.Warn.Warn("could not remove pi extension '%s'", name)
		}
	}
	return true
}

// skillsEnabled is true when a skill Source with the URL of the skill
// Source need is in AB_SKILLS: under that name, or a Source of yours with
// another name for the same repository.
func skillsEnabled(finder *sources.Finder, st Start, need string) bool {
	want := skillSlug(finder, st, need)
	for _, n := range sources.SplitList(st.Skills) {
		if n == need {
			return true
		}
		if want != "" && skillSlug(finder, st, n) == want {
			return true
		}
	}
	return false
}

// skillSlug gives the repository of the skill Source name as the skill
// Sources see it, or "" when there is no such Source or its file is bad.
func skillSlug(finder *sources.Finder, st Start, name string) string {
	path, found := finder.Find(name, st.SkillsUserDir, st.SkillsSharedDir)
	if found != sources.Found {
		return ""
	}
	desc, ok := sources.Read(st.SchemaDir, "skill-source", path, io.Discard)
	if !ok {
		return ""
	}
	return sources.RepoSlug(desc.Values["url"])
}

// byStart is true when a start installed the extension name: its record
// says so, or, with no record (an install that stopped before it), its
// mark.
func byStart(home, name string) bool {
	rec := recDir(home) + "/" + name
	if sources.IsFile(rec) {
		return sources.RecordValue(rec, "SOURCE") == "1"
	}
	m := extDir(home) + "/" + name + "/" + mark
	if firstLine(m) != name {
		return false
	}
	data, err := os.ReadFile(m)
	if err != nil {
		return false
	}
	return slices.Contains(strings.Split(string(data), "\n"), "SOURCE=1")
}

// entries gives the names in dir that do not start with a dot, in byte
// order, as the glob <dir>/* of bash with LC_ALL=C. With dirs, only the
// directories, also through a link, as the glob <dir>/*/.
func entries(dir string, dirs bool) []string {
	list, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var names []string
	for _, e := range list {
		if strings.HasPrefix(e.Name(), ".") {
			continue
		}
		if dirs && !sources.IsDir(dir+"/"+e.Name()) {
			continue
		}
		names = append(names, e.Name())
	}
	slices.Sort(names)
	return names
}
