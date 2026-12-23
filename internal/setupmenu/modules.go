package setupmenu

import (
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/gitsource"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/settings"
)

// The section of the Modules. It lists the Modules (shared, yours and from
// git) with their Settings and Secrets. A number toggles a Module in
// AB_MCP. Turning a Module on asks for its Settings and for the Secrets
// that it lacks. "e <number>" asks for all of them again, and replaces a
// Secret only for a new value. A Module from git shows its state and its
// origin text. "a <number>" installs it, allows it, or allows its update.
//
// The menu reads a Module with the Go reader (manifest.Load and
// Engine.View), and runs no code of it. The code of a Script module (its
// mcp.sh) runs only through the Script port: its mcp_check and its
// mcp_secret_value. It never runs for a Module from git with no valid
// Consent.

// gitEntry is the state of a Module from git in the menu.
type gitEntry struct {
	// state is the state of gitsource.State, and clash is "shared" or
	// "yours" for a name clash.
	state, clash string
	// gone: "no consent", and the version directory of the link is gone.
	gone bool
	// skip: you skipped the pending version.
	skip bool
	// reason is the reason of a bad source, origin the origin text, and
	// url the URL of the version that the menu reads. All three are in
	// their visible form.
	reason, origin, url string
}

// modInfo is what the menu knows of a Module: the records of the Go
// reader (manifest.Module.Records), as mcp_load reads them.
type modInfo struct {
	// bad: the menu cannot read the Module (status 2 or more of mcp_load,
	// or a Module from git that the menu does not read). reason is the
	// reason, or empty.
	bad    bool
	reason string

	m      *manifest.Module
	dir    string
	origin manifest.Origin
	s      manifest.Settings
	status int
	// problem is the message of status 1.
	problem string

	desc        string
	config      []string // the Settings, in the order of the Manifest
	required    []string
	lists       []string
	missing     []string // the Settings with no value that the Module needs
	secrets     []string
	forEach     []string
	secretHelp  map[string]string
	settingHelp map[string]string
	hasCode     bool
}

// notReserved gives the keys that are not reserved names
// (settings_not_reserved). The menu reads, sets, shows and forgets only
// these.
func (in *modInfo) notReserved(keys []string) []string {
	var out []string
	for _, k := range keys {
		if in.m == nil || !in.m.Reserved(k) {
			out = append(out, k)
		}
	}
	return out
}

// reserved gives the reason of the first Setting with a reserved name
// (setting_reserved_reason). ok false: no Setting has one.
func (in *modInfo) reserved() (why string, ok bool) {
	for _, k := range in.config {
		if in.m != nil && in.m.Reserved(k) {
			return k + " is a reserved name: rename this setting", true
		}
	}
	return "", false
}

// --- The names and the places ------------------------------------------------

// listNames gives the names of the entries of dir that do not start with
// ".", in the order of their bytes.
func listNames(dir string) []string {
	list, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []string
	for _, e := range list {
		if !strings.HasPrefix(e.Name(), ".") {
			out = append(out, e.Name())
		}
	}
	return out
}

// lexists is true when path exists, also as a dangling link.
func lexists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

// moduleNames gives the names of the Modules, sorted, each one time
// (setup_mcp_names). They come from the places of the Modules, the source
// files, mcp.git/ and the records of the Modules from git.
func (mn *Menu) moduleNames() []string {
	seen := map[string]bool{}
	for _, d := range mn.defaultPlaces() {
		for _, n := range listNames(d) {
			if nameRE.MatchString(n) && mn.findIn(d, n) != "" {
				seen[n] = true
			}
		}
	}
	for _, n := range listNames(mn.paths.sourcesDir()) {
		if strings.HasSuffix(n, ".toml") && isFile(filepath.Join(mn.paths.sourcesDir(), n)) {
			seen[strings.TrimSuffix(n, ".toml")] = true
		}
	}
	for _, d := range []string{mn.paths.gitDir(), filepath.Join(mn.paths.gitData(), "records")} {
		for _, n := range listNames(d) {
			n, _, _ = strings.Cut(n, ".")
			if nameRE.MatchString(n) {
				seen[n] = true
			}
		}
	}
	out := make([]string, 0, len(seen))
	for n := range seen {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}

// entries gives the names of the entries of the section. context7 is
// always on: it shows only with a source file of its name (a name clash).
func (mn *Menu) entries() []string {
	var out []string
	for _, n := range mn.moduleNames() {
		if _, git := mn.git[n]; n != "context7" || git {
			out = append(out, n)
		}
	}
	return out
}

// defaultPlaces are the places of the Modules, in the order of the search
// (MCP_DIRS): yours, the Modules from git, the shared ones.
func (mn *Menu) defaultPlaces() []string {
	return []string{mn.paths.localDir(), mn.paths.gitDir(), mn.paths.sharedDir()}
}

// findIn gives the directory of the Module <name> in the place <place>: a
// directory with a module.toml or an mcp.sh (mcp_find_in). In mcp.git/,
// it is the version directory of the link. "" when there is none.
func (mn *Menu) findIn(place, name string) string {
	dir := filepath.Join(place, name)
	if place == mn.paths.gitDir() {
		link, ok := mn.sync.Store.Link(name)
		if !ok || link.Dir == "" {
			return ""
		}
		dir = link.Dir
	}
	if isFile(filepath.Join(dir, "module.toml")) || isFile(filepath.Join(dir, "mcp.sh")) {
		return dir
	}
	return ""
}

// find gives the first directory of the Module in the places.
func (mn *Menu) find(name string, places []string) (string, bool) {
	for _, p := range places {
		if d := mn.findIn(p, name); d != "" {
			return d, true
		}
	}
	return "", false
}

// places gives the places where the menu reads the Module <name>
// (setup_git_dirs):
//   - a Module that is not from git: the places of the search;
//   - "not allowed yet": its pending directory;
//   - "removed" with a name clash: the other Module (mcp.local/, mcp/);
//   - else mcp.git/. In "update waits", that is the installed version,
//     which the start uses. The pending version shows only on the update
//     screen.
func (mn *Menu) places(name string) []string {
	switch mn.gitState(name) {
	case "":
		return mn.defaultPlaces()
	case "not allowed yet":
		return []string{filepath.Join(mn.paths.gitData(), "pending")}
	case "removed":
		if mn.git[name].clash != "" {
			return []string{mn.paths.localDir(), mn.paths.sharedDir()}
		}
	}
	return []string{mn.paths.gitDir()}
}

// kind gives the kind of the Module in dir (mcp_kind): local, git or
// shared.
func (mn *Menu) kind(dir string) string {
	switch filepath.Dir(dir) {
	case mn.paths.localDir():
		return "local"
	case filepath.Join(mn.paths.gitData(), "versions"), filepath.Join(mn.paths.gitData(), "pending"):
		return "git"
	}
	return "shared"
}

// --- The Modules from git ----------------------------------------------------

// gitPrime reads the state of each Module from git (setup_git_prime).
func (mn *Menu) gitPrime() {
	mn.git = map[string]*gitEntry{}
	for _, n := range mn.moduleNames() {
		if !nameRE.MatchString(n) {
			continue
		}
		st, ok := mn.sync.State(n)
		if !ok {
			continue
		}
		reason, _ := manifest.ShownForm(st.Reason)
		e := &gitEntry{state: st.State, clash: st.Clash, reason: reason}
		e.gone = st.State == "no consent" && st.LinkDir == ""
		e.skip = (st.State == "not allowed yet" || st.State == "update waits") && mn.sync.Skipped(n)
		origin, url := st.Origin, st.URL
		if st.LinkDir != "" {
			tree := strings.TrimPrefix(filepath.Base(st.LinkDir), n+".")
			if r, ok := consent.ReadRecord(mn.recordPath(n, tree+".install")); ok {
				url = r["URL"]
			}
		}
		// "not allowed yet": the menu reads the pending version, so its
		// URL and its commit. "update waits": the menu reads the installed
		// version, and the line under the entry names the commit of the
		// update.
		if st.State == "not allowed yet" || st.State == "update waits" {
			if r, ok := consent.ReadRecord(mn.recordPath(n, "pending")); ok {
				commit := r["COMMIT"]
				good := commitRE.MatchString(commit)
				if st.State == "not allowed yet" {
					url = r["URL"]
					origin = manifest.ShownText(url)
					if good {
						origin += ", commit " + commit[:7]
					}
				} else if good {
					origin += " · the update: commit " + commit[:7]
				}
			}
		}
		e.origin = origin
		e.url = manifest.ShownText(url)
		mn.git[n] = e
	}
}

// recordPath gives the path of the record <name>.<suffix>.
func (mn *Menu) recordPath(name, suffix string) string {
	return filepath.Join(mn.paths.gitData(), "records", name+"."+suffix)
}

// gitState gives the state of the Module from git <name>, or "".
func (mn *Menu) gitState(name string) string {
	if e, ok := mn.git[name]; ok {
		return e.state
	}
	return ""
}

// gitNoCode is true when the menu reads the Module from git with no valid
// Consent. Then it reads only its module.toml, and runs no code of it.
func (mn *Menu) gitNoCode(name string) bool {
	s := mn.gitState(name)
	return s == "not allowed yet" || s == "no consent"
}

// gitNoFiles is true when the Module from git can come on with no read of
// its Manifest: "not installed", or "no consent" with no version
// directory. Its item brings the files.
func (mn *Menu) gitNoFiles(name string) bool {
	e, ok := mn.git[name]
	return ok && (e.state == "not installed" || e.gone)
}

// gitClash gives the other Module with the name of the Module from git.
func (mn *Menu) gitClash(name string) string {
	src := filepath.Join(mn.paths.sourcesDir(), name+".toml")
	if mn.git[name].clash == "yours" {
		return "your module '" + name + "' in " + mn.paths.localDir() + "; rename " + src
	}
	return "the shared module '" + name + "'; rename " + src
}

// gitRemoved gives the text of the state "removed". The start removes the
// Module only when its source file is surely gone.
func (mn *Menu) gitRemoved(name string) string {
	if mn.sync.SourceGone(name) {
		return "removed: the next start removes it"
	}
	return "removed: its source file is not a file that agentbox can read; the files stay"
}

// gitText gives the text of a Module from git that the menu does not read
// (setup_git_text): a bad source, a name clash, "not installed",
// "removed", and "no consent" with no version directory. ok false for
// each other Module. A removed Module with a name clash does not hide the
// other Module: the menu reads that one.
func (mn *Menu) gitText(name string) (string, bool) {
	e, ok := mn.git[name]
	if !ok {
		return "", false
	}
	switch e.state {
	case "bad source":
		return e.reason, true
	case "name clash":
		return "NOT USABLE: name clash with " + mn.gitClash(name), true
	case "not installed":
		if e.reason != "" {
			return "not installed (" + e.reason + ")", true
		}
		return "not installed", true
	case "no consent":
		if e.gone {
			return "(not allowed yet) the files of its version are gone", true
		}
	case "removed":
		if e.clash == "" {
			return mn.gitRemoved(name), true
		}
	}
	return "", false
}

// gitItem gives the item "a" of the Module from git. ok false: it has
// none.
func (mn *Menu) gitItem(name string) (string, bool) {
	switch mn.gitState(name) {
	case "not installed":
		return "Install and allow", true
	case "not allowed yet", "no consent":
		return "Allow this module", true
	case "update waits":
		return "Allow the update", true
	}
	return "", false
}

// gitLine gives the line under the Module from git with the number n:
// "from git", the origin text, and the item "a <n>" when it has one. A
// bad source with the name of another Module shows the name clash too. A
// version that you skipped shows "skipped", and its item still allows it.
func (mn *Menu) gitLine(name, n string) string {
	e := mn.git[name]
	line := "from git"
	if e.origin != "" {
		line += ", " + e.origin
	}
	switch {
	case e.state == "bad source" && e.clash != "":
		line += " · NOT USABLE: name clash with " + mn.gitClash(name)
	case e.state == "removed" && e.clash != "":
		if mn.sync.SourceGone(name) {
			line += " · " + mn.gitRemoved(name) + " · NOT USABLE until then: the start leaves out both modules '" + name + "'"
		} else {
			line += " · " + mn.gitRemoved(name) + " · NOT USABLE: the start leaves out both modules '" + name + "'"
		}
	}
	if e.skip {
		line += " · skipped: no start asks for this version"
	}
	if item, ok := mn.gitItem(name); ok {
		line += " · a " + n + ": " + item
	}
	return line
}

// consentOK is true when dir is the version directory of the link of the
// Module from git <name>, and the records of its tree give a Consent
// (mcp_git_consent_ok). The check before code runs (mcp_bind).
func (mn *Menu) consentOK(name, dir string) bool {
	link, ok := mn.sync.Store.Link(name)
	if !ok || link.Dir == "" || link.Dir != dir {
		return false
	}
	_, ok = mn.sync.Store.Consent(name, strings.TrimPrefix(filepath.Base(dir), name+"."))
	return ok
}

// --- The info of a Module ----------------------------------------------------

// info gives the info of the Module <name>, from the cache or from a new
// read (setup_module_info). A change of a Setting empties the cache.
func (mn *Menu) info(name string) *modInfo {
	if in, ok := mn.infos[name]; ok {
		return in
	}
	in := mn.load(name)
	mn.infos[name] = in
	return in
}

// load reads the Module <name> as mcp_load does, two times: with the
// values of the environment, then with the values of the menu too. The
// environment wins, as at a start. Status 2 or more makes it bad.
func (mn *Menu) load(name string) *modInfo {
	if text, ok := mn.gitText(name); ok {
		return &modInfo{bad: true, reason: text}
	}
	dir, ok := mn.find(name, mn.places(name))
	if !ok {
		return &modInfo{bad: true}
	}
	if !isFile(filepath.Join(dir, "module.toml")) {
		// A Module with only an mcp.sh: an old-format Module does not load.
		if isFile(filepath.Join(dir, "mcp.sh")) {
			return &modInfo{bad: true, reason: "old format: see README, Converting a module"}
		}
		return &modInfo{bad: true, reason: dir + " changed while agentbox read it: start again"}
	}
	origin := manifest.Shared
	switch mn.kind(dir) {
	case "local":
		origin = manifest.Local
	case "git":
		origin = manifest.Git
	}
	m, err := manifest.Load(os.DirFS(dir), manifest.Source{Name: name, Origin: origin, Dir: dir, SchemaDir: mn.paths.SchemaDir})
	if err != nil {
		return &modInfo{bad: true}
	}
	path, _ := mn.env("PATH")
	where := manifest.Where{ConfigFile: mn.paths.ConfigFile, Home: mn.paths.Home, Path: filepath.SplitList(path)}
	if v := mn.engine.View(ctx, m, mn.settings(m, false), where); v.Status() > 1 {
		return &modInfo{bad: true, reason: firstLine(v.Message())}
	}
	s := mn.settings(m, true)
	v := mn.engine.View(ctx, m, s, where)
	if v.Status() > 1 {
		return &modInfo{bad: true, reason: firstLine(v.Message())}
	}
	in := &modInfo{m: m, dir: dir, origin: origin, s: s, secretHelp: map[string]string{}, settingHelp: map[string]string{}}
	// The records of mcp_load (mcp_manifest_record, lib/mcp.sh). A tab or
	// a new line in a help text becomes a space, as in the bash menu.
	help := strings.NewReplacer("\t", " ", "\n", " ")
	for _, r := range m.Records(&v) {
		switch r[0] {
		case "module":
			in.hasCode = r[1] != ""
		case "description":
			in.desc = r[1]
		case "setting":
			in.config = append(in.config, r[1])
			if r[3] != "" {
				in.required = append(in.required, r[1])
			}
			if r[4] != "" {
				in.lists = append(in.lists, r[1])
			}
		case "setting-help":
			in.settingHelp[r[1]] = help.Replace(r[2])
		case "secrets":
			in.secrets = append(in.secrets, r[1])
		case "for-each-secret":
			in.forEach = append(in.forEach, r[1])
		case "secret-help":
			in.secretHelp[r[1]] = help.Replace(r[2])
		case "failed":
			if r[2] == "missing-setting" {
				in.missing = append(in.missing, r[1])
			}
		case "status":
			in.status = v.Status()
			in.problem = r[2]
		}
	}
	return in
}

// settings gives the values of the Settings of m that are not reserved:
// the value of the environment, and with menu also the value of the menu,
// saved or not (setup_apply_settings). The place of a value of the menu is
// its line in config.toml, or "setup (not saved)". A value of the
// environment wins, also an empty one.
func (mn *Menu) settings(m *manifest.Module, menu bool) manifest.Settings {
	s := manifest.Settings{}
	for _, k := range m.SettingKeys() {
		if m.Reserved(k) {
			continue
		}
		if v, ok := mn.env(k); ok {
			if v != "" {
				s[k] = manifest.Value{Text: v}
			}
			continue
		}
		v := mn.get(k, "")
		if !menu || v == "" {
			continue
		}
		place := mn.at[k]
		if _, ok := mn.pending[k]; ok {
			place = "setup (not saved)"
		}
		s[k] = manifest.Value{Text: v, Place: place}
	}
	return s
}

// reason gives why the menu cannot read the Module, or a general text.
func (mn *Menu) reason(name string) string {
	if r := mn.info(name).reason; r != "" {
		return r
	}
	return "cannot be read (run agentbox to see why)"
}

// problem gives the first problem for which a start would leave the
// Module out, with the values of the menu (setup_module_problem). The
// cache keeps it until a Setting changes. In this order:
//   - a Setting with a reserved name;
//   - nothing while a Setting is missing: the status says NEEDED;
//   - the problem of status 1 (a value that fails its Check);
//   - a Module from git with no valid Consent: no code runs;
//   - the mcp_check of a Script module.
func (mn *Menu) problem(name string) string {
	if p, ok := mn.problems[name]; ok {
		return p
	}
	p := mn.problemNow(name)
	mn.problems[name] = p
	return p
}

func (mn *Menu) problemNow(name string) string {
	in := mn.info(name)
	if in.bad {
		return ""
	}
	if why, ok := in.reserved(); ok {
		return why
	}
	switch {
	case in.status == 1 && len(in.missing) > 0:
		return ""
	case in.status == 1:
		return firstLine(in.problem)
	case mn.gitNoCode(name):
		return ""
	case in.origin == manifest.Git && !mn.consentOK(name, in.dir):
		return manifest.NotAllowedText
	case in.hasCode:
		return firstLine(mn.ports.Script.Check(name, mn.places(name), in.s))
	}
	return ""
}

// moduleStatus gives the line under the Module with the number n: its
// Settings, and whether its Secrets are there. Empty for a Module with
// neither. A Setting with a reserved name does not show: the reason of
// NOT USABLE names it.
func (mn *Menu) moduleStatus(name, n string) string {
	in := mn.info(name)
	problem := mn.problems[name]
	if len(in.config)+len(in.secrets) == 0 && problem == "" {
		return ""
	}
	var parts []string
	for _, k := range in.notReserved(in.config) {
		v := mn.get(k, "")
		if ev, ok := mn.env(k); ok {
			parts = append(parts, k+"="+manifest.ShownText(ev)+" (environment)")
		} else if v != "" {
			parts = append(parts, k+"="+v)
		} else if slices.Contains(in.missing, k) {
			parts = append(parts, k+" NEEDED")
		} else {
			parts = append(parts, k+" (default)")
		}
	}
	for _, s := range in.secrets {
		switch {
		case hasKey(mn.secrets, s):
			parts = append(parts, "secret "+s+": new")
		case mn.hasSecret(s):
			parts = append(parts, "secret "+s+": stored")
		default:
			parts = append(parts, "secret "+s+": MISSING")
		}
	}
	if problem != "" {
		parts = append(parts, "NOT USABLE: "+problem)
	}
	out := strings.Join(parts, " · ")
	if len(in.config)+len(in.secrets) > 0 {
		out += " · e " + n
	}
	return out
}

func hasKey(m map[string]string, k string) bool {
	_, ok := m[k]
	return ok
}

// hasSecret is true when the Secret exists or one is pending.
func (mn *Menu) hasSecret(s string) bool { return hasKey(mn.secrets, s) || mn.has[s] }

// --- The acts ----------------------------------------------------------------

// moduleAct acts on the Module <name>: the entry with the number text n.
// It gives the status of a signal that stopped the item "a", or 0.
func (mn *Menu) moduleAct(name, n, cmd string) int {
	if !nameRE.MatchString(name) {
		mn.say("  '%s' cannot be used: run.sh takes names of a-z, 0-9 and - only; rename its file", name)
		return 0
	}
	switch cmd {
	case "a":
		if _, ok := mn.gitItem(name); ok {
			return mn.allow(name)
		}
		if _, ok := mn.git[name]; ok {
			mn.say("  module %s: nothing to install or allow now", name)
		} else {
			mn.say("  a is for the modules from git; %s is not one", name)
		}
		return 0
	case "e":
		mn.moduleSettings(name, n, true)
		mn.warn(name, n)
		return 0
	}
	// The entry of context7 shows only the name clash of a source file.
	if name == "context7" {
		mn.say("  context7 is always on; rename the source file of the name clash")
		return 0
	}
	list := strings.ReplaceAll(mn.get("AB_MCP", ""), ",", " ")
	on := inList(name, list)
	// One that cannot be read can only go: the start would leave it out.
	// A Module from git that is not installed yet can come on.
	if !on && !mn.gitNoFiles(name) && mn.info(name).bad {
		mn.say("  module %s: %s; not turned on", name, mn.reason(name))
		return 0
	}
	mn.recordList("AB_MCP", listToggle(name, list), "")
	if on {
		mn.forget(name)
		return 0
	}
	if !mn.gitNoFiles(name) {
		mn.moduleSettings(name, n, false)
	}
	mn.warn(name, n)
	return 0
}

// allow runs the item "a" of the Module from git (setup_git_allow). The
// install message names AB_MCP as the menu has it now, unless the
// environment sets it. Then the menu reads the Modules again.
func (mn *Menu) allow(name string) int {
	abMCP, ok := mn.env("AB_MCP")
	if !ok {
		abMCP = mn.get("AB_MCP", "")
	}
	if status := mn.ports.Allow(name, abMCP); status != 0 {
		return status
	}
	mn.infos = map[string]*modInfo{}
	mn.problems = map[string]string{}
	mn.prime()
	return 0
}

// warn says so when a start would leave the Module out (setup_module_warn).
// A Module from git that is not installed or not allowed yet gets a note
// with its item.
func (mn *Menu) warn(name, n string) {
	switch mn.gitState(name) {
	case "not installed", "not allowed yet", "no consent":
		item, _ := mn.gitItem(name)
		mn.say("  note: agentbox leaves %s out of the start until you allow it: a %s (%s)", name, n, item)
	}
	if p := mn.problem(name); p != "" {
		mn.say("  note: agentbox leaves %s out of the start until this is fixed: %s", name, p)
	}
}

// forget forgets the pending Settings and Secrets of the Module, turned
// off before they were saved.
func (mn *Menu) forget(name string) {
	in := mn.info(name)
	for _, s := range in.secrets {
		delete(mn.secrets, s)
	}
	// Not a reserved name: AB_MCP holds the change that turned it off.
	for _, k := range in.notReserved(in.config) {
		delete(mn.pending, k)
	}
	mn.dropInfo()
}

// dropInfo empties the caches of the Modules: a Setting changed, and the
// Secrets of a Module can follow a Setting.
func (mn *Menu) dropInfo() {
	mn.infos = map[string]*modInfo{}
	mn.problems = map[string]string{}
}

// recordList keeps a list key that a toggle changed to list. It is no
// change when it names the items of the file, or the items of def when the
// file does not set the key.
func (mn *Menu) recordList(key, list, def string) {
	f := mn.fileValue(key)
	switch {
	case strings.HasPrefix(f, "set") && sameSet(strings.TrimPrefix(f, "set "), list):
		delete(mn.pending, key)
	case f == "unset" && sameSet(def, list):
		delete(mn.pending, key)
	default:
		mn.pending[key] = "set " + list
	}
}

// record keeps a change of a Setting of a Module. A change that gives the
// value of the file again is no change. For a list Setting, the order and
// the commas do not count.
func (mn *Menu) record(key, change string) {
	f := mn.fileValue(key)
	mn.dropInfo()
	if change == f || (mn.lists[key] && strings.HasPrefix(change, "set") && strings.HasPrefix(f, "set") &&
		sameSet(strings.TrimPrefix(change, "set "), strings.TrimPrefix(f, "set "))) {
		delete(mn.pending, key)
		return
	}
	mn.pending[key] = change
}

// moduleSettings asks for the Settings and the Secrets of the Module with
// the number n (setup_module_settings). With all, it asks for the Secrets
// that exist too.
func (mn *Menu) moduleSettings(name, n string, all bool) {
	in := mn.info(name)
	if in.bad {
		mn.say("  module %s: %s", name, mn.reason(name))
		return
	}
	// The menu does not edit a Setting with a reserved name.
	for _, k := range in.config {
		if in.m.Reserved(k) {
			mn.say("  %s is a reserved name: rename this setting", k)
		}
	}
	required := in.required
	for _, k := range in.notReserved(in.config) {
		// No question: a new image pin must not take an answer that a script
		// gives for a Secret.
		if in.m.ImagePinOnly(k) {
			if all {
				h := in.settingHelp[k]
				if h != "" {
					h = ": " + h
				}
				mn.say("  %s (setting of %s, image pin%s): to change it, edit %s", k, name, h, mn.paths.ConfigFile)
			}
			continue
		}
		// A changed Setting empties the cache: read the info again.
		now := mn.info(name)
		h := now.settingHelp[k]
		if h != "" {
			h = ": " + h
		}
		// A Setting that the Module needs but that is not required (a
		// server URL uses it) can stay empty for now.
		switch {
		case slices.Contains(required, k):
			mn.askValue(k, "setting of "+name+h, true)
		case slices.Contains(now.missing, k):
			mn.askValue(k, "setting of "+name+", needed"+h, false)
		default:
			mn.askValue(k, "setting of "+name+", optional"+h, false)
		}
	}
	in = mn.info(name)
	// Its Secrets can come from its code (mcp_secret_value), which does
	// not run.
	if mn.gitNoCode(name) && in.hasCode {
		if len(in.secrets) > 0 {
			mn.say("  the secrets of %s: allow it first (a %s), then use e %s. Its code (mcp.sh) can make them, and it runs only after your consent", name, n, n)
		}
		return
	}
	if why, ok := in.reserved(); ok {
		if len(in.secrets) > 0 {
			mn.say("  the menu does not ask for the secrets of %s until you rename the setting: %s", name, why)
		}
		return
	}
	for _, s := range in.secrets {
		mn.askSecret(s, name, all)
	}
}

// askValue asks for the value of the Setting key of a Module, and keeps
// it (setup_ask_value). A required Setting cannot stay empty.
func (mn *Menu) askValue(key, text string, required bool) {
	cur := mn.get(key, "")
	for {
		reply, ok := mn.read("  " + key + " (" + text + ") [" + cur + "]; Enter keeps it, - unsets: ")
		if !ok {
			return
		}
		reply = trimSpace(reply)
		switch {
		case reply == "":
			if ev, _ := mn.env(key); required && cur == "" && ev == "" {
				mn.say("  %s is needed", key)
				continue
			}
			return
		case reply == "-":
			if required {
				mn.say("  %s is needed", key)
				continue
			}
			mn.record(key, "unset")
			return
		}
		// config.toml refuses a terminal control character in a value,
		// and bytes that are not UTF-8.
		shown, notUTF8 := manifest.ShownForm(reply)
		if notUTF8 {
			mn.say("  a value in UTF-8: this value has bytes that are not UTF-8")
			continue
		}
		if shown != reply {
			mn.say("  a value without control characters")
			continue
		}
		mn.record(key, "set "+reply)
		return
	}
}

// askSecret asks for the Secret of the Module: when it is missing, or with
// replace when it exists too. Then a new value replaces it. Before the
// prompt of a Module from git with a help text, a fixed sentence says
// that its author wrote the help.
func (mn *Menu) askSecret(secret, name string, replace bool) {
	if mn.hasSecret(secret) && !replace {
		return
	}
	in := mn.info(name)
	help, hasHelp := in.secretHelp[secret]
	// Only for a version from git: a removed Module with a name clash
	// shows the other Module.
	switch mn.gitState(name) {
	case "installed", "update waits", "not allowed yet", "no consent":
		if help != "" {
			mn.say("  The author of module %s (%s) wrote this help, not agentbox.", name, mn.git[name].url)
		}
	}
	if !hasHelp || help == "" {
		help = "see the module's README section"
	}
	var prompt string
	if mn.hasSecret(secret) {
		state := "stored"
		if hasKey(mn.secrets, secret) {
			state = "entered, not saved yet"
		}
		prompt = "  secret " + secret + " is " + state + "; a new value replaces it (" + help + "; hidden; Enter keeps it): "
	} else {
		prompt = "  secret " + secret + " for " + name + " (" + help + "; hidden; Enter: later): "
	}
	reply, ok := mn.readHidden(prompt)
	if !ok {
		// The end of the input: nothing to store, also for a part of a
		// line.
		return
	}
	reply = trimSpace(reply)
	if reply == "" {
		return
	}
	value, ok := mn.secretValue(name, secret, reply)
	if !ok || value == "" {
		mn.say("  module %s cannot make the secret from that; not stored", name)
		return
	}
	mn.secrets[secret] = value
}

// secretValue gives the value of the Secret for what you typed
// (setup_secret_value): the value of Engine.StoredSecret, or of the
// mcp_secret_value of a Script module. It works also at status 1: you can
// type the token before the Setting is saved. The code of the Module gets
// the values of the menu. A Module from git with no valid Consent gives
// the typed value, and nothing when it has an mcp.sh.
func (mn *Menu) secretValue(name, secret, typed string) (string, bool) {
	in := mn.info(name)
	if _, reserved := in.reserved(); reserved || in.bad {
		return "", false
	}
	if mn.gitNoCode(name) {
		if in.hasCode {
			return "", false
		}
		return typed, true
	}
	proof := consent.None()
	if in.origin == manifest.Git {
		// The check before code runs (mcp_bind): the Consent of the link.
		if !mn.consentOK(name, in.dir) {
			return "", false
		}
		proof, _ = mn.sync.Store.Prove(name, in.m.Tree())
	}
	value, problems, err := mn.engine.StoredSecret(ctx, in.m, in.s, secret, []byte(typed), proof)
	switch {
	case errors.Is(err, manifest.ErrScript):
		return mn.ports.Script.SecretValue(name, mn.places(name), secret, typed, in.s)
	case err != nil || len(problems) > 0:
		return "", false
	}
	return string(value), true
}

// asBadFile is errors.As for a bad settings file.
func asBadFile(err error, bad **settings.BadFile) bool { return errors.As(err, bad) }

// commitRE is the form of a commit in a record of a Module from git.
var commitRE = regexp.MustCompile(`^[0-9a-f]{40}$`)

// gitCheckValues checks the URL of the item "g" with the rules of a source
// file.
func gitCheckValues(url string) (string, bool) { return gitsource.CheckValues(url, "") }
