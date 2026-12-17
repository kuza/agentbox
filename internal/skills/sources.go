package skills

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/sources"
)

// Start has the places and the Settings of the skill Sources of a start.
type Start struct {
	// SchemaDir is the directory of the schemas (lib/toml-schema).
	SchemaDir string
	// Home is the directory of your files, with the list of the converted
	// old files.
	Home string
	// UserDir is your directory of skill Sources (skills.local.d), and
	// SharedDir the shared one (skills.d).
	UserDir, SharedDir string
	// SkillsDir is the skills directory.
	SkillsDir string
	// List is the list of the enabled Sources (AB_SKILLS).
	List string
	// Warn gives the warnings of the start.
	Warn sources.Warner
	// Stderr gets the messages, also the output of each sync.
	Stderr io.Writer
}

// SkillSource is the kind of a skill Source for sources.Finder.Load.
func SkillSource(schemaDir, userDir, sharedDir string) sources.Source {
	return sources.Source{
		Setting: "AB_SKILLS", What: "skill source", Kind: "skill-source",
		SchemaDir: schemaDir, Dirs: []string{userDir, sharedDir},
	}
}

// Sources installs an enabled Source that is missing, syncs again a Source
// whose file changed, and removes the skills of a Source that you
// disabled (skills_sources, lib/skills.sh). It compares with the record of
// the repository. A Source with changed values syncs at its installed
// commit, so that a changed "only" does not also upgrade it. It does not
// touch the skills of a sync by hand, with no Source.
//
// A bad Source stops the start: Sources gives false, with the reason on
// stderr. A failed sync gives a warning, and the start goes on with what
// is installed.
func Sources(kids *children.Children, st Start) bool {
	finder, err := sources.NewFinder(st.Home, st.Stderr)
	if err != nil {
		fmt.Fprintf(st.Stderr, "error: %v\n", err)
		return false
	}
	kind := SkillSource(st.SchemaDir, st.UserDir, st.SharedDir)
	enabledURL := map[string]string{}
	sourceOfSlug := map[string]string{}
	for _, name := range sources.SplitList(st.List) {
		desc, ok := finder.Load(kind, name)
		if !ok {
			return false
		}
		url := desc.Values["url"]
		// The same form as the record (SKILLS_ONLY) and as v0.1.x.
		only := sources.SortedList(desc.Values["only"])
		subdir, err := sources.Subdir(desc.Values["subdir"], desc.Path+": subdir")
		if err != nil {
			fmt.Fprintln(st.Stderr, err)
			return false
		}
		slug := sources.RepoSlug(url)
		// The record is for each repository: two Sources of one
		// repository would overwrite the skills of each other at each
		// start.
		if other, ok := sourceOfSlug[slug]; ok {
			fmt.Fprintf(st.Stderr, "error: AB_SKILLS: sources '%s' and '%s' both use %s;"+
				" make them one source (its \"only\" lists the skills of both)\n", other, name, url)
			return false
		}
		sourceOfSlug[slug] = name
		prefix := desc.Values["prefix"]
		if !desc.Has("prefix") {
			owner, _, _ := strings.Cut(slug, "__")
			prefix = sources.ASCIILower(owner)
		}
		ref := desc.Values["ref"]
		enabledURL[name] = url

		rec := st.SkillsDir + "/.sources/" + slug
		want := [6]string{url, only, prefix, name, ref, subdir}
		var have [6]string
		if sources.IsFile(rec) {
			have = [6]string{
				sources.RecordValue(rec, "URL"), sources.SortedList(sources.RecordValue(rec, "SKILLS_ONLY")),
				sources.RecordValue(rec, "SKILLS_PREFIX"), sources.RecordValue(rec, "SOURCE"),
				sources.RecordValue(rec, "REF"), sources.RecordValue(rec, "SKILLS_SUBDIR"),
			}
		}
		if want == have {
			continue
		}

		// Pinned: that ref. Changed values of an installed Source: the
		// installed commit, so that only the selection changes. New: the
		// default branch.
		at := ref
		if at == "" && sources.IsFile(rec) && sources.RecordValue(rec, "URL") == url {
			at = sources.RecordValue(rec, "COMMIT")
		}
		fmt.Fprintf(st.Stderr, "agentbox: syncing skills from '%s' (%s)\n", name, url)
		o := Options{
			URL: url, Ref: at, Dir: st.SkillsDir, Only: only, Subdir: subdir,
			Prefix: prefix, PrefixSet: true, Source: name, Pin: ref,
		}
		if Sync(kids, o, st.Stderr, st.Stderr) != 0 {
			st.Warn.Warn("could not sync skills from '%s'; continuing with what is installed", name)
		}
	}

	// The Sources that a start installed and that are disabled now, or
	// whose URL changed.
	for _, f := range glob(st.SkillsDir + "/.sources") {
		if !sources.IsFile(f) {
			continue
		}
		src := sources.RecordValue(f, "SOURCE")
		if src == "" {
			continue
		}
		url := sources.RecordValue(f, "URL")
		if enabledURL[src] == url {
			continue
		}
		fmt.Fprintf(st.Stderr, "agentbox: removing skills of disabled source '%s' (%s)\n", src, url)
		if Remove(Options{URL: url, Dir: st.SkillsDir}, st.Stderr, st.Stderr) != 0 {
			st.Warn.Warn("could not remove skills from '%s'", src)
		}
	}
	return true
}

// glob gives the paths of the entries of dir that do not start with a
// dot, in byte order, as the glob <dir>/* of bash with LC_ALL=C.
func glob(dir string) []string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var paths []string
	for _, e := range entries {
		if e.Name()[0] != '.' {
			paths = append(paths, filepath.Join(dir, e.Name()))
		}
	}
	slices.Sort(paths)
	return paths
}
