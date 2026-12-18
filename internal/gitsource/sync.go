package gitsource

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/manifest/index"
	"github.com/kuza/agentbox/internal/sources"
)

// --- The write lock ----------------------------------------------------------

// lockFile gives the path of the write lock.
func (s *Sync) lockFile() string { return filepath.Join(s.data(), "lock") }

// takeLock takes the write lock mcp.git.d/lock, and waits while another
// process holds it (mcp_git_lock). While it waits, it looks for a signal.
// Nothing to do when the sync holds it already. false: no lock, after a
// signal or with a warning.
func (s *Sync) takeLock() bool {
	if s.lock != nil {
		return true
	}
	if err := os.MkdirAll(s.data(), 0o777); err != nil {
		s.warn("cannot open %s: the modules from git stay as they are", s.lockFile())
		return false
	}
	f, err := os.OpenFile(s.lockFile(), os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
	if err != nil {
		s.warn("cannot open %s: the modules from git stay as they are", s.lockFile())
		return false
	}
	told, tries := false, 0
	for !s.stopped() {
		err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			s.lock = f
			return true
		}
		switch {
		case errors.Is(err, syscall.EWOULDBLOCK):
			if !told {
				s.say("another agentbox process holds the lock %s: agentbox waits for it", s.lockFile())
				told = true
			}
		case errors.Is(err, syscall.EINTR):
		default:
			// Try one more time, then give the warning.
			if tries++; tries > 1 {
				f.Close()
				s.warn("cannot lock %s: the modules from git stay as they are", s.lockFile())
				return false
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	f.Close()
	return false
}

// unlock releases the write lock.
func (s *Sync) unlock() {
	if s.lock != nil {
		s.lock.Close()
		s.lock = nil
	}
}

// --- The cleanup and the removal ---------------------------------------------

// cleanup removes what a stop of an install or a fetch left of the Module
// <name> (mcp_git_cleanup), under the write lock:
//   - a pending directory with no pending record, and a pending record
//     with no pending directory;
//   - a skip record whose version is no longer the pending version;
//   - with a link of the exact form: the version directories and the
//     records of each other tree;
//   - with no link: each version directory, and the records of each tree
//     that has no Consent. The install again needs the records with a
//     Consent.
//
// With a link of another form, no version directory and no record goes.
// The trees go only under the use lock exclusive, with no wait. If a
// start holds the use lock, they stay for a later start.
func (s *Sync) cleanup(name string) {
	pend, rec := s.pendingDir(name), s.record(name, "pending")
	if sources.IsDir(pend) && !sources.Exists(rec) {
		os.RemoveAll(pend)
	} else if sources.IsFile(rec) && !sources.IsDir(pend) {
		removeFile(rec)
	}
	if lexists(s.record(name, "skip")) && !s.skipped(name) {
		removeFile(s.record(name, "skip"))
	}
	keep := ""
	if t, has := s.linkTree(name); has {
		if t == "" {
			return
		}
		keep = t
	}
	var gone []string
	for _, f := range glob(filepath.Join(s.data(), "versions", name) + ".*") {
		t := strings.TrimPrefix(filepath.Base(f), name+".")
		if treeOK(t) && t != keep {
			gone = append(gone, f)
		}
	}
	recs := glob(filepath.Join(s.data(), "records", name) + ".*.install")
	recs = append(recs, glob(filepath.Join(s.data(), "records", name)+".*.consent")...)
	for _, f := range recs {
		t := strings.TrimPrefix(filepath.Base(f), name+".")
		t = t[:strings.LastIndex(t, ".")]
		if !treeOK(t) || t == keep {
			continue
		}
		if keep == "" && s.pairOK(name, t) {
			continue
		}
		gone = append(gone, f)
	}
	if len(gone) > 0 {
		_ = s.Store.WithUseExclusive(func() error { return removeAll(gone) })
	}
}

// removeAll removes each path (rm -rf). The error is the first one.
func removeAll(paths []string) error {
	var first error
	for _, p := range paths {
		if err := os.RemoveAll(p); err != nil && first == nil {
			first = err
		}
	}
	return first
}

// removalNames gives the names that the sync removes, in the order of the
// files (mcp_git_removal_names). Such a name has data of a Module from
// git on disk, and its source file is surely gone.
func (s *Sync) removalNames() []string {
	var names []string
	seen := map[string]bool{}
	d := s.data()
	var files []string
	for _, pat := range []string{filepath.Join(s.linkDir(), "*"), filepath.Join(d, "pending", "*"),
		filepath.Join(d, "versions", "*"), filepath.Join(d, "records", "*")} {
		files = append(files, glob(pat)...)
	}
	for _, f := range files {
		n, _, _ := strings.Cut(filepath.Base(f), ".")
		if seen[n] {
			continue
		}
		seen[n] = true
		if nameOK(n) && s.sourceGone(n) {
			names = append(names, n)
		}
	}
	return names
}

// secretNameRE is the name filter of uninstall for a Secret name from a
// file.
var secretNameRE = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]*$`)

// removalSecrets gives the Podman Secrets of the Module <name> that are
// on this host (mcp_git_removal_secrets). The names come from its cache
// index (also the for_each names) and from the Manifest of its link. If
// podman cannot list the Secrets, each name stays in the list.
func (s *Sync) removalSecrets(name string) []string {
	var names []string
	f := filepath.Join(s.Cache, "modules", "git", name)
	if sources.IsFile(f) {
		if data, err := os.ReadFile(f); err == nil {
			// A damaged file gives the pairs that it has.
			fields, _ := index.Read(data)
			for i := 0; i+1 < len(fields); i += 2 {
				switch fields[i] {
				case "secrets", "own_secrets", "caller_secret", "secrets.for_each":
					names = append(names, index.List(fields[i+1])...)
				}
			}
		}
	}
	if m, ok := s.loadLinked(name); ok && len(m.Problems()) == 0 {
		d := m.Declared()
		names = append(names, m.Secrets()...)
		names = append(names, d.OwnSecrets...)
		names = append(names, d.CallerSecret)
	}
	if len(names) == 0 {
		return nil
	}
	// An empty list from podman is a list: no Secrets on the host.
	out, err := exec.Command("podman", "secret", "ls", "--format", "{{.Name}}").Output()
	listed := err == nil
	have := map[string]bool{}
	for _, l := range strings.Split(string(out), "\n") {
		have[l] = true
	}
	slices.Sort(names)
	names = slices.Compact(names)
	var found []string
	for _, k := range names {
		// A name from a file is data: the name filter of uninstall.
		if !secretNameRE.MatchString(k) || (listed && !have[k]) {
			continue
		}
		found = append(found, k)
	}
	return found
}

// stamp gives the stamp of the update check of the Module: its time is
// the time of the last check.
func (s *Sync) stamp(name string) string {
	return filepath.Join(s.Cache, "modules-git-checked", name)
}

// remove removes the Module <name> (mcp_git_remove), under the write
// lock. The caller checks that its source file is gone. The steps:
//  1. module_remove with the owner key git:<name>: what the Module runs
//     stops. After a signal, no file goes, and the next start does the
//     removal again.
//  2. The pending directory, the pending record, the skip record and the
//     stamp of the update check go.
//  3. The link, the version directories and the other records go, under
//     the use lock exclusive, with no wait. If a start holds the use
//     lock, they stay, and a later start removes them.
//
// The Secrets, the images and the cache index stay: uninstall needs the
// index. In the state "removed", a warning names the Secrets and the
// Settings that stay.
func (s *Sync) remove(name string) {
	d := s.data()
	warn := false
	var st State
	var secrets []string
	if got, ok := s.state(name); ok && got.State == "removed" {
		warn, st = true, got
		// Before the files go: the Manifest gives names too.
		secrets = s.removalSecrets(name)
	}
	s.moduleRemove("git:" + name)
	if s.stopped() {
		return
	}
	failed := removeAll([]string{s.pendingDir(name), s.record(name, "pending"), s.record(name, "skip"), s.stamp(name)}) != nil
	var gone []string
	if lexists(filepath.Join(s.linkDir(), name)) {
		gone = append(gone, filepath.Join(s.linkDir(), name))
	}
	for _, pat := range []string{filepath.Join(d, "versions", name) + ".*", filepath.Join(d, "records", name) + ".*"} {
		for _, f := range glob(pat) {
			if lexists(f) {
				gone = append(gone, f)
			}
		}
	}
	busy := false
	if len(gone) > 0 {
		err := s.Store.WithUseExclusive(func() error { return removeAll(gone) })
		if errors.Is(err, consent.ErrBusy) {
			busy = true
		} else if err != nil {
			failed = true
		}
	}
	if !warn {
		return
	}
	s.Removed = append(s.Removed, name)
	more := ""
	switch {
	case busy:
		more = " Another start uses its files now: a later start removes them."
	case failed:
		more = fmt.Sprintf(" agentbox cannot remove all its files in %s: a later start tries again.", d)
	}
	// With a Module of yours or a shared Module of that name, the name
	// stays in AB_MCP for that Module.
	if st.Clash == "" && inSetting(s.ABMCP, name) {
		more += " Remove it from AB_MCP."
	}
	if len(secrets) > 0 {
		more += " Its secrets stay: podman secret rm " + strings.Join(secrets, " ") + "."
	}
	from := "from git"
	if st.Origin != "" {
		from += ", " + st.Origin
	}
	s.warn("MCP module '%s' (%s) is removed: its source file %s is gone.%s Its settings stay in config.toml: %s*",
		name, from, filepath.Join(s.sourcesDir(), name+".toml"), more, manifest.GitPrefix(name))
}

// inSetting is true when ",<list>," has <name> between two commas or
// spaces.
func inSetting(list, name string) bool {
	re := regexp.MustCompile(`[,\t\n\v\f\r ]` + regexp.QuoteMeta(name) + `[,\t\n\v\f\r ]`)
	return re.MatchString("," + list + ",")
}

// --- The bash helper (until tickets 21 and 26) -------------------------------

// helper gives the command of lib/mcp-git-helper.sh with args.
func (s *Sync) helper(args ...string) *exec.Cmd {
	cmd := exec.Command("bash", append([]string{filepath.Join(s.ScriptDir, "lib", "mcp-git-helper.sh")}, args...)...)
	cmd.Stdout = s.Stdout
	cmd.Stderr = s.Stderr
	cmd.Env = append(os.Environ(), "AB_HOME="+s.home(), "AB_WARNINGS_FILE="+s.Warner.File)
	return cmd
}

// moduleRemove stops what the Module with the owner key runs
// (module_remove of lib/sidecars.sh, through the helper). That is its
// sidecars, their copies in the cache and its host services. The helper
// gets no signal from the sync. It has a trap for SIGINT, SIGTERM and
// SIGHUP, so a Ctrl-C does not stop it part way.
func (s *Sync) moduleRemove(key string) {
	cmd := s.helper("module-remove", key)
	cmd.Stdin = nil
	_ = cmd.Run()
}

// --- Pending versions, skips and the screens ---------------------------------

// pendingLoad checks the Manifest of the pending version of <name>
// (mcp_git_pending_load). No code of the Module runs. true: the declared
// view is complete. A Manifest that fails a check refuses the Module, for
// example a literal one-label .domain or a newer format. Then the pending
// version goes, and the next start fetches again. For each other failure
// (for example a fault of the reader), the pending version stays. After a
// signal: false, with no warning. The caller holds the write lock.
func (s *Sync) pendingLoad(name string) bool {
	dir := s.pendingDir(name)
	status, why, code := 0, "", ""
	switch {
	case !sources.IsFile(filepath.Join(dir, "module.toml")) && sources.IsFile(filepath.Join(dir, "mcp.sh")):
		// A module with only mcp.sh has the old format (mcp_old_format).
		status, why = 2, "old format: see README, Converting a module"
	case !sources.IsFile(filepath.Join(dir, "module.toml")):
		status, why = 4, dir+"/module.toml: no such file"
	default:
		m, err := manifest.Load(os.DirFS(dir), manifest.Source{Name: name, Origin: manifest.Git, Dir: dir, SchemaDir: s.schemaDir()})
		switch {
		case err != nil:
			status, why = 3, dir+"/module.toml: the reader of the manifest failed"
		case len(m.Problems()) > 0:
			p := m.Problems()[0]
			status, why, code = 2, p.Text, p.Code
		}
	}
	if status == 0 {
		return true
	}
	if s.stopped() {
		return false
	}
	s.asked = true
	r, _ := consent.ReadRecord(s.record(name, "pending"))
	url := shown(r["URL"], 200)
	why = shown(why, 400)
	if status != 2 {
		s.warn("cannot read the pending version of module '%s' (%s): it waits", name, why)
		return false
	}
	if code == "newer-format" {
		// The problem text of format 2 already gives the advice.
		advice := ": run `agentbox update`"
		if strings.Contains(why, "agentbox update") {
			advice = ""
		}
		s.warn("%s: the manifest of module '%s' has a newer format than this agentbox reads (%s); agentbox does not install module '%s'%s", url, name, why, name, advice)
	} else {
		s.warn("%s: the manifest of module '%s' fails a check (%s); agentbox does not install module '%s'", url, name, why, name)
	}
	removeFile(s.record(name, "pending"))
	os.RemoveAll(dir)
	return false
}

// skipped is true when you skipped the pending version of <name> (the
// quiet no, mcp_git_skipped). Then the skip record has the TREE, the URL
// and the SUBDIR of the pending record.
func (s *Sync) skipped(name string) bool {
	if !s.hasPending(name) {
		return false
	}
	skip, ok := consent.ReadRecord(s.record(name, "skip"))
	if !ok {
		return false
	}
	pend, ok := consent.ReadRecord(s.record(name, "pending"))
	if !ok {
		return false
	}
	return treeOK(skip["TREE"]) && skip["TREE"] == pend["TREE"] && skip["URL"] == pend["URL"] && skip["SUBDIR"] == pend["SUBDIR"]
}

// skipNote gives one line for the skipped version of <name> in a manual
// run of check-updates.sh (mcp_git_skip_note). A start says nothing.
func (s *Sync) skipNote(name string) {
	if !s.Now {
		return
	}
	r, ok := consent.ReadRecord(s.record(name, "pending"))
	if !ok {
		return
	}
	c := r["COMMIT"]
	if !idRE.MatchString(c) {
		c = ""
	}
	if t, has := s.linkTree(name); has && t != "" && s.pairOK(name, t) {
		at := ""
		if c != "" {
			at = " to commit " + short(c)
		}
		s.say("MCP module '%s': you skipped its update%s. Run agentbox setup to allow it.", name, at)
	} else {
		at := ""
		if c != "" {
			at = " at commit " + short(c)
		}
		s.say("MCP module '%s': you skipped its version%s. Run agentbox setup to allow it.", name, at)
	}
}

// skip writes the skip record of <name>: the answer "s" at the consent
// prompt or the update prompt (mcp_git_skip). The values are the ones
// that the screen showed. The caller holds the write lock. false: the
// pending version changed, or the record cannot be written, with a
// warning.
func (s *Sync) skip(name, tree, commit, url, sub string) bool {
	d := s.data()
	r, ok := consent.ReadRecord(s.record(name, "pending"))
	if !s.hasPending(name) || !ok || r["TREE"] != tree || r["COMMIT"] != commit || r["URL"] != url || r["SUBDIR"] != sub {
		s.warn("the pending version of module '%s' changed; look at it again", name)
		return false
	}
	err := os.MkdirAll(filepath.Join(d, "tmp"), 0o777)
	var tmp *os.File
	if err == nil {
		tmp, err = os.CreateTemp(filepath.Join(d, "tmp"), "skip.")
	}
	if err == nil {
		tmp.Close()
		err = writeRecord(tmp.Name(), "MODULE", name, "URL", r["URL"], "SUBDIR", r["SUBDIR"], "TREE", tree, "COMMIT", commit)
		if err == nil {
			err = os.Rename(tmp.Name(), s.record(name, "skip"))
		}
		if err != nil {
			os.Remove(tmp.Name())
		}
	}
	if err != nil {
		s.warn("cannot write %s: the next start asks again for module '%s'", s.record(name, "skip"), name)
		return false
	}
	return true
}

// canAsk is true when the sync can show a consent screen and ask
// (mcp_git_can_ask). The screen goes to stderr, so it must be a terminal.
// At a start, stdin must be a terminal too. In agentbox setup, piped input
// is enough.
func (s *Sync) canAsk() bool {
	return isTerminal(2) && (s.Menu || isTerminal(0))
}

// consent shows the consent screen or the update screen of the pending
// version of <name>, and asks (mcp_git_consent). A yes installs the
// version that the screen showed. A no, Enter, the end of the input or a
// signal leave the pending version. The write lock is free during the
// screen and the prompt, so that other starts do not wait for the answer.
// Only one start shows the screen of a Module: the screen lock
// mcp.git.d/screen/<name>.lock, with no wait. If another start holds it,
// this start shows no screen, and the Module waits. The answer "s" skips
// this version: the quiet no. The items of agentbox setup show the screen
// also after a skip. The write lock can be free at the end.
func (s *Sync) consent(name string) {
	// The quiet no: you skipped this version. Only the items of agentbox
	// setup show its screen.
	if !s.Menu && s.skipped(name) {
		s.skipNote(name)
		return
	}
	dir := filepath.Join(s.data(), "screen")
	os.MkdirAll(dir, 0o777)
	path := filepath.Join(dir, name+".lock")
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
	if err != nil {
		s.asked = true
		s.warn("cannot open %s: module '%s' waits for your consent", path, name)
		return
	}
	defer f.Close()
	if syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		s.asked = true
		s.say("MCP module '%s': another start shows its consent screen now; the module waits", name)
		return
	}
	s.consentAsk(name)
}

// consentAsk is the work of consent, under the screen lock
// (mcp_git_consent_ask). A Module with an installed version with a valid
// Consent gets the update screen. Else the consent screen. In the state
// "no consent", no start shows a screen, so the prompt has no "s".
func (s *Sync) consentAsk(name string) {
	r, ok := consent.ReadRecord(s.record(name, "pending"))
	if !ok {
		return
	}
	tree, commit := r["TREE"], r["COMMIT"]
	if !treeOK(tree) || !idRE.MatchString(commit) {
		return
	}
	old, choices := "", "y/N/s"
	// The link on disk.
	if t, has := s.linkTree(name); has && t != "" && isDirNoLink(s.versionDir(name, t)) && s.pairOK(name, t) {
		if _, ok := consent.ReadRecord(s.record(name, t+".install")); ok {
			old = t
		}
	}
	if old == "" && lexists(filepath.Join(s.linkDir(), name)) {
		choices = "y/N"
	}
	if !s.pendingLoad(name) {
		return
	}
	reply, ok := s.screen(name, old, choices, r)
	if !ok || s.stopped() {
		return
	}
	hint := ": run agentbox setup to allow it"
	if s.Menu {
		hint = ""
	}
	yes := strings.HasPrefix(reply, "y") || strings.HasPrefix(reply, "Y")
	switch {
	case (reply == "s" || reply == "S") && choices == "y/N/s":
		// The quiet no. Only the exact answer: "sure" is a no. The pending
		// version stays, and the skip record names its tree.
		if !s.takeLock() || !s.skip(name, tree, commit, r["URL"], r["SUBDIR"]) {
			return
		}
		next := "Run agentbox setup to allow it."
		if s.Menu {
			next = "Its item stays in the menu."
		}
		if old != "" {
			s.say("you skipped the update of MCP module '%s' to commit %s. No start asks again until a new version comes. %s The installed version stays in use.", name, short(commit), next)
		} else {
			s.say("you skipped MCP module '%s' at commit %s. No start asks again until a new version comes. %s", name, short(commit), next)
		}
		return
	case !yes && old != "":
		s.say("the update of MCP module '%s' waits for your consent%s; the installed version stays in use", name, hint)
		return
	case !yes:
		s.say("MCP module '%s' waits for your consent%s", name, hint)
		return
	}
	if !s.takeLock() {
		return
	}
	s.install(name, tree, commit, r["URL"], r["SUBDIR"], false)
}

// screen runs the screen of the helper (mcp_git_screen of
// lib/mcp-git.sh), with the write lock. The helper reads the declared
// views, and then writes "ready" on its file descriptor 3: the sync
// releases the write lock. Then the helper shows the screen and the
// prompt, and writes the answer on file descriptor 3. A signal goes to
// the helper. ok false: the helper showed no screen.
func (s *Sync) screen(name, old, choices string, r consent.Record) (reply string, ok bool) {
	pr, pw, err := os.Pipe()
	if err != nil {
		s.asked = true
		s.warn("cannot show the consent screen of module '%s': %v", name, err)
		return "", false
	}
	menu := ""
	if s.Menu {
		menu = "1"
	}
	cmd := s.helper("screen", name, menu, choices, old, r["URL"], r["SUBDIR"], r["COMMIT"], r["TREE"])
	cmd.Stdin = os.Stdin
	cmd.ExtraFiles = []*os.File{pw}
	if err := s.start(cmd, false); err != nil {
		pr.Close()
		pw.Close()
		if !errors.Is(err, errStopped) {
			s.asked = true
			s.warn("cannot show the consent screen of module '%s': %v", name, err)
		}
		return "", false
	}
	pw.Close()
	in := bufio.NewReader(pr)
	line, err := in.ReadString('\n')
	ready := err == nil && line == "ready\n"
	if ready {
		s.unlock()
		s.asked = true
		reply, _ = in.ReadString('\n')
		reply = strings.TrimSuffix(reply, "\n")
	}
	pr.Close()
	_ = cmd.Wait()
	s.ended()
	if !ready {
		// The helper gave the reason.
		s.asked = true
		return "", false
	}
	return reply, true
}

// --- The sync ----------------------------------------------------------------

// recordIsSource is true when the record names the source of the Module:
// its URL, REF and SUBDIR are the ones of src (mcp_git_record_is_source).
func recordIsSource(file string, src Source) bool {
	r, ok := consent.ReadRecord(file)
	return ok && r["URL"] == src.URL && r["REF"] == src.Ref && r["SUBDIR"] == src.Subdir
}

// sourceCheck checks the source of <name> in the sync, after state
// (mcp_git_source_check). mode gets:
//
//	update  the installed version (a valid Consent) differs from the
//	        source, and no pending version of the source waits. Fetch
//	        one. The installed version stays in use until the yes.
//	new     the pending version of the state "not allowed yet" comes from
//	        an older source: fetch again.
//	""      no fetch for the source.
//
// A pending version of an older source goes, when the source names the
// installed version again. Then go is false, and the Module is
// "installed".
func (s *Sync) sourceCheck(name string, st State) (mode string, goOn bool) {
	rec := s.record(name, "pending")
	switch st.State {
	case "installed", "update waits":
		inst := s.record(name, strings.TrimPrefix(filepath.Base(st.LinkDir), name+".")+".install")
		if !recordIsSource(inst, st.Source) {
			if st.State == "installed" || !recordIsSource(rec, st.Source) {
				s.say("MCP module '%s': its source file changed; agentbox fetches the version that it names", name)
				return "update", true
			}
		} else if st.State == "update waits" && !recordIsSource(rec, st.Source) {
			s.say("MCP module '%s': its source file names the installed version again; its pending version goes", name)
			removeFile(rec)
			os.RemoveAll(s.pendingDir(name))
			return "", false
		}
	case "not allowed yet":
		if !recordIsSource(rec, st.Source) {
			s.say("MCP module '%s': its source file changed; agentbox fetches the version that it names", name)
			return "new", true
		}
	}
	return "", true
}

// installValues gives the values of the install record of <tree>
// (mcp_git_install_values). false: no record, or a value fails a rule of
// the source file.
func (s *Sync) installValues(name, tree string) (src Source, commit string, ok bool) {
	r, ok := consent.ReadRecord(s.record(name, tree+".install"))
	if !ok {
		return Source{}, "", false
	}
	sub, err := sources.Subdir(r["SUBDIR"], "SUBDIR")
	if err != nil || !idRE.MatchString(r["COMMIT"]) || r["TREE"] != tree || strings.HasPrefix(r["REF"], "-") ||
		sub != r["SUBDIR"] || !urlOK(r["URL"]) {
		return Source{}, "", false
	}
	return Source{URL: r["URL"], Ref: r["REF"], Subdir: sub}, r["COMMIT"], true
}

// againTree gives the tree of the install again (mcp_git_again_tree).
// These must be true:
//   - the link or its version directory is gone;
//   - no pending version waits;
//   - the records of one tree give a Consent. With a link, that tree is
//     the tree of the link. With no link, only one tree can have such
//     records.
func (s *Sync) againTree(name string) (tree string, src Source, commit string, ok bool) {
	if s.hasPending(name) {
		return "", Source{}, "", false
	}
	if t, has := s.linkTree(name); has {
		if t == "" || lexists(s.versionDir(name, t)) || !s.pairOK(name, t) {
			return "", Source{}, "", false
		}
		tree = t
	} else {
		for _, f := range glob(filepath.Join(s.data(), "records", name) + ".*.install") {
			t := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(f), name+"."), ".install")
			if !treeOK(t) || !s.pairOK(name, t) {
				continue
			}
			if tree != "" {
				return "", Source{}, "", false
			}
			tree = t
		}
		if tree == "" {
			return "", Source{}, "", false
		}
	}
	src, commit, ok = s.installValues(name, tree)
	if !ok {
		return "", Source{}, "", false
	}
	return tree, src, commit, true
}

// pendingAllowed gives the values of the pending record of <name> when you
// allowed its tree (mcp_git_pending_allowed). Then the records of that
// tree give a Consent with the URL and the SUBDIR of the pending record.
// This occurs when an install stopped at a busy use lock.
func (s *Sync) pendingAllowed(name string) (consent.Record, bool) {
	if !s.hasPending(name) {
		return nil, false
	}
	p, ok := consent.ReadRecord(s.record(name, "pending"))
	if !ok || !treeOK(p["TREE"]) || !idRE.MatchString(p["COMMIT"]) {
		return nil, false
	}
	c, ok := s.Store.Consent(name, p["TREE"])
	if !ok || c["URL"] != p["URL"] || c["SUBDIR"] != p["SUBDIR"] {
		return nil, false
	}
	return p, true
}

// updateWaits handles the state "update waits" (mcp_git_update_waits). At
// a terminal, or in agentbox setup: the update screen. Else the Manifest
// check runs. This is also true at a start for a version that you
// skipped. A refused Manifest removes the pending version. Then a warning:
// the installed version stays in use, and the update waits for agentbox
// setup. A skipped version gets no warning.
func (s *Sync) updateWaits(name string) {
	if s.canAsk() && (s.Menu || !s.skipped(name)) {
		s.consent(name)
		return
	}
	if !s.pendingLoad(name) {
		return
	}
	if s.skipped(name) {
		s.skipNote(name)
		return
	}
	s.warn("an update of MCP module '%s' waits for your consent: run agentbox setup to read it and allow it; this session uses the installed version", name)
}

// checkDue is true when the update check of <name> runs now
// (mcp_git_check_due). The check is only for a Module with an installed
// version, with an https:// URL and no ref. In a manual run of
// check-updates.sh, it runs each time. Else AB_CHECK_UPDATES=0 stops it.
// AB_UPGRADE=1 runs it with no test of the stamp. Else it runs when there
// is no stamp, or when the time of the stamp is in the future. It also
// runs when the stamp is older than AB_UPDATE_EVERY seconds (default 6
// hours).
func (s *Sync) checkDue(name string, st State) bool {
	if st.State != "installed" && st.State != "update waits" {
		return false
	}
	if !strings.HasPrefix(st.URL, "https://") || st.Ref != "" {
		return false
	}
	if s.Now {
		return true
	}
	if s.CheckUpdates == "0" {
		return false
	}
	if s.Upgrade == "1" {
		return true
	}
	every := int64(21600)
	if v, err := strconv.ParseInt(s.UpdateEvery, 10, 64); err == nil && isDigits(s.UpdateEvery) {
		every = v
	}
	info, err := os.Stat(s.stamp(name))
	if err != nil {
		return true
	}
	t, now := info.ModTime().Unix(), time.Now().Unix()
	// A stamp in the future (a clock that was wrong, a backup) is due too.
	return t > now || now-t >= every
}

func isDigits(v string) bool {
	if v == "" {
		return false
	}
	for _, c := range v {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// Run is the sync of the Modules from git at a start (mcp_git_sync).
// Under the write lock, it removes what a stop left in tmp/ and the
// temporary files .add-* of the item "Add a module from git". It runs the
// cleanup of each source file. It removes each Module from git whose
// source file is gone. Then it does the work of syncOne for each source
// file. A failure gives a warning, and the start goes on. After a signal,
// it stops, and the caller exits with the status of Signal. The bash
// caller (mcp_git_go) writes "agentbox: stopped".
func (s *Sync) Run() {
	var names []string
	for _, f := range glob(filepath.Join(s.sourcesDir(), "*.toml")) {
		if sources.IsFile(f) {
			names = append(names, strings.TrimSuffix(filepath.Base(f), ".toml"))
		}
	}
	gone := s.removalNames()
	adds := glob(filepath.Join(s.sourcesDir(), ".add-*"))
	if len(names) == 0 && len(gone) == 0 && len(adds) == 0 {
		return
	}
	if s.takeLock() {
		// Each user of tmp/ holds the write lock. Thus what is in tmp/
		// now is left from a stop.
		entries, _ := os.ReadDir(filepath.Join(s.data(), "tmp"))
		for _, e := range entries {
			os.RemoveAll(filepath.Join(s.data(), "tmp", e.Name()))
		}
		// The item "Add a module from git" writes its temporary files
		// .add-* under the write lock too.
		for _, f := range glob(filepath.Join(s.sourcesDir(), ".add-*")) {
			if info, err := os.Lstat(f); err == nil && info.Mode().IsRegular() {
				os.Remove(f)
			}
		}
		for _, n := range names {
			if nameOK(n) {
				s.cleanup(n)
			}
		}
		// The removal: again under the lock, because the item "Add a
		// module from git" writes source files under the lock too.
		for _, n := range s.removalNames() {
			if s.stopped() {
				break
			}
			s.remove(n)
		}
	} else {
		names = nil
	}
	for _, n := range names {
		if s.stopped() {
			break
		}
		// The consent prompt releases the lock.
		if !s.takeLock() {
			break
		}
		s.syncOne(n)
	}
	s.unlock()
}

// Allow is the items "Install and allow", "Allow this module" and "Allow
// the update" of agentbox setup for the Module <name> (mcp_git_allow). It
// does the work of the sync on this Module with Menu, under the write
// lock. The consent screen shows also when the input is not a terminal.
// stderr must be a terminal: the screen goes there.
func (s *Sync) Allow(name string) {
	s.Menu = true
	s.asked = false
	if !isTerminal(2) {
		fmt.Fprintf(s.Stdout, "agentbox: MCP module '%s' waits: the consent screen needs a terminal on the standard error of agentbox setup, and it is not one\n", name)
		return
	}
	// A wrong name gives the message "nothing to install" below.
	if nameOK(name) {
		if s.takeLock() {
			s.cleanup(name)
			s.syncOne(name)
		} else {
			s.asked = true
		}
	}
	s.unlock()
	if s.stopped() {
		return
	}
	// No screen and no install: the state changed, or the fetch failed or
	// gave the same tree. The item still ends with a message.
	if !s.asked {
		st, _ := s.state(name)
		at := ""
		if st.State != "" {
			at = " (state: " + st.State + ")"
		}
		s.say("MCP module '%s': nothing to install or allow now%s", name, at)
	}
}

// syncOne is the work of the sync on <name>, under the write lock (the
// lock can be free at the end) (mcp_git_sync_one):
//   - a changed source gives a pending version, and the installed version
//     stays in use (sourceCheck). The same tree as the installed version
//     changes only the records (sameTree).
//   - a pending version with a tree that you allowed (an install that a
//     busy use lock stopped) installs with no question (pendingAllowed);
//   - the update check, when it is due (checkDue): a new version of the
//     default branch gives a pending version, and the update screen. Its
//     stamp gets the time of the check.
//   - the install again from the recorded commit (againTree), with no
//     question when the tree agrees;
//   - a Module in the state "not installed" goes into its pending
//     directory.
//
// The consent screen follows for a pending version that this sync
// fetched, and for one that waits from an earlier start. The screen shows
// only when canAsk allows it. Else the pending version waits for agentbox
// setup.
//
// With Menu, no update check runs. In the state "no consent", the
// recorded commit of the link comes into the pending directory, and then
// the consent screen shows. With no install record of the link, the
// version of the source comes.
func (s *Sync) syncOne(name string) {
	st, ok := s.state(name)
	if !ok {
		return
	}
	src := st.Source
	again, commit, mode := "", "", ""
	waitsOrNot := st.State == "not allowed yet" || st.State == "no consent" || st.State == "update waits"
	fetchMode, goOn := s.sourceCheck(name, st)
	var p consent.Record
	allowed := false
	if goOn && fetchMode == "" && waitsOrNot {
		p, allowed = s.pendingAllowed(name)
	}
	switch {
	case !goOn:
		return
	case fetchMode != "":
		mode = fetchMode
	case allowed:
		// An install that a busy use lock stopped: no question again.
		s.say("MCP module '%s': you allowed the tree of its pending version before; agentbox installs it", name)
		// The Manifest check of the screen path (a later agentbox can
		// have stricter rules).
		if s.pendingLoad(name) {
			s.install(name, p["TREE"], p["COMMIT"], p["URL"], p["SUBDIR"], false)
		}
		return
	case !s.Menu && s.checkDue(name, st):
		// The update check: a new version of the default branch.
		mode = fetchCheck
	case st.State == "not allowed yet":
		// A pending version from an earlier start: the screen again, at a
		// terminal.
		if s.canAsk() {
			s.consent(name)
		}
		return
	case st.State == "update waits":
		s.updateWaits(name)
		return
	default:
		handled := false
		if st.State == "not installed" || st.State == "no consent" {
			if t, v, c, ok := s.againTree(name); ok {
				again, src, commit, handled = t, v, c, true
				s.say("MCP module '%s': the files of its version are gone; agentbox installs commit %s again", name, short(commit))
			}
		}
		if !handled && s.Menu && st.State == "no consent" {
			handled = true
			// The item "Allow this module": the recorded commit of the
			// link.
			if st.LinkTree != "" {
				if v, c, ok := s.installValues(name, st.LinkTree); ok {
					src, commit = v, c
					s.say("MCP module '%s': agentbox fetches its recorded commit %s for your consent", name, short(commit))
				}
			}
		}
		if !handled && st.State != "not installed" {
			return
		}
	}
	fetchAs := mode
	if fetchAs == "new" {
		fetchAs = fetchNew
	}
	ok = s.fetch(name, src, commit, fetchAs)
	if s.stopped() {
		return
	}
	// A failed fetch gave its warning.
	if !ok {
		s.asked = true
	}
	if mode == fetchCheck {
		// The stamp, also after a failure: with no network, the next
		// starts do not wait for git again.
		f := s.stamp(name)
		if os.MkdirAll(filepath.Dir(f), 0o777) == nil {
			now := time.Now()
			if os.Chtimes(f, now, now) != nil {
				if h, err := os.OpenFile(f, os.O_WRONLY|os.O_CREATE, 0o666); err == nil {
					h.Close()
				}
			}
		}
		// After a failure, an update of an earlier start still waits.
		if !ok && st.State == "update waits" {
			s.updateWaits(name)
			return
		}
	}
	if !ok {
		return
	}
	if again != "" {
		// The Consent of the records covers the tree, not the commit.
		r, _ := consent.ReadRecord(s.record(name, "pending"))
		if r["TREE"] == again {
			if s.pendingLoad(name) {
				s.install(name, again, r["COMMIT"], r["URL"], r["SUBDIR"], true)
			}
			return
		}
		s.warn("the recorded commit %s of module '%s' gives another tree than the one that you allowed: it needs your consent again", short(commit), name)
	}
	// The same tree as the installed version: no pending version.
	if !s.hasPending(name) {
		return
	}
	if mode == fetchUpdate || mode == fetchCheck {
		s.updateWaits(name)
		return
	}
	// A pending version that this sync made.
	if s.canAsk() {
		s.consent(name)
	} else {
		s.pendingLoad(name)
	}
}
