package gitsource

import (
	"errors"
	"os"
	"path/filepath"
	"strings"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/manifest/index"
	"github.com/kuza/agentbox/internal/sources"
)

// The results of dirTree that are not a tree id.
var (
	// errNotFile: the directory has an entry that is not a file or a
	// directory (a link).
	errNotFile = errors.New("not a file or a directory")
	// errRead: git or a read of the directory failed.
	errRead = errors.New("cannot read the files")
)

// dirTree gives the git tree id of the directory <dir>, as git makes it
// from the files (mcp_git_dir_tree). Each file gets its id from git
// hash-object -w --no-filters. Its mode is 100755 if the owner can run it
// (the rule of git), else 100644. Each directory is a tree (git mktree).
// The objects go into the bare repository <repo>.
func (s *Sync) dirTree(repo, dir string) (string, error) {
	list, err := os.ReadDir(dir)
	if err != nil {
		return "", errRead
	}
	var entries []string
	var files []string
	var modes []string
	for _, e := range list {
		p := filepath.Join(dir, e.Name())
		switch {
		case e.Type().IsDir():
			id, err := s.dirTree(repo, p)
			if err != nil {
				return "", err
			}
			entries = append(entries, "040000 tree "+id+"\t"+e.Name())
		case e.Type().IsRegular():
			info, err := e.Info()
			if err != nil {
				return "", errRead
			}
			mode := "100644"
			if info.Mode().Perm()&0o100 != 0 {
				mode = "100755"
			}
			files = append(files, p)
			modes = append(modes, mode)
		default:
			return "", errNotFile
		}
	}
	// One git hash-object for each group of files.
	for start := 0; start < len(files); start += 100 {
		end := min(start+100, len(files))
		args := append([]string{"hash-object", "-w", "--no-filters", "--"}, files[start:end]...)
		r := s.git(nil, repo, nil, args...)
		if r.err != nil {
			return "", errRead
		}
		ids := strings.Split(strings.TrimRight(string(r.out), "\n"), "\n")
		if len(ids) != end-start {
			return "", errRead
		}
		for i, id := range ids {
			entries = append(entries, modes[start+i]+" blob "+id+"\t"+filepath.Base(files[start+i]))
		}
	}
	var in []byte
	for _, e := range entries {
		in = append(in, e...)
		in = append(in, 0)
	}
	if in == nil {
		in = []byte{}
	}
	id, ok := s.git(in, repo, nil, "mktree", "-z").line()
	if !ok {
		return "", errRead
	}
	return id, nil
}

// install installs the pending version of the Module <name> after the
// yes (mcp_git_install). <tree>, <commit>, <url> and <subdir> are the
// values that the screen showed. With again, it is the install again of a
// version whose files are gone, with no screen. The caller holds the
// write lock. The steps:
//  1. The pending record still has <tree>, <commit>, <url> and <subdir>.
//  2. The files of the pending directory, with their executable bits,
//     give <tree>. Else the pending version goes.
//     A version directory of <tree> that the link does not use is left
//     from an earlier install, and the pending version replaces it. It
//     goes only under the use lock exclusive, with no wait. If a start
//     holds that lock, the pending version waits.
//  3. module_remove with the owner key: what the old version runs stops.
//  4. The pending directory becomes versions/<name>.<tree>/.
//  5. The install record and the consent record of <tree>.
//  6. A new link in tmp/, renamed over mcp.git/<name>: the one commit
//     point. Before it, the old version is valid; after it, the new one.
//  7. The pending record and the skip record go. The cache index of the
//     new version.
//
// After a signal, the install starts no new step up to step 4, and the
// pending version stays. A failure before step 4 keeps the old version,
// and the pending version stays. A failure after step 4 and before step
// 6 keeps the old version, but loses the pending version. Then the next
// cleanup removes the rest, and the next start fetches again. ok false:
// no install, with a warning. After a signal, no warning.
func (s *Sync) install(name, tree, commit, url, sub string, again bool) bool {
	d := s.data()
	pend := s.pendingDir(name)
	rec := s.record(name, "pending")
	vdir := s.versionDir(name, tree)
	s.asked = true
	if s.stopped() {
		return false
	}
	r, ok := consent.ReadRecord(rec)
	if !ok || r["TREE"] != tree || r["COMMIT"] != commit || r["URL"] != url || r["SUBDIR"] != sub ||
		!isDirNoLink(pend) {
		s.warn("the pending version of module '%s' changed; look at it again", name)
		return false
	}
	var tmp string
	err := os.MkdirAll(filepath.Join(d, "tmp"), 0o777)
	if err == nil {
		err = os.MkdirAll(filepath.Join(d, "versions"), 0o777)
	}
	if err == nil {
		err = os.MkdirAll(s.linkDir(), 0o777)
	}
	if err == nil {
		tmp, err = os.MkdirTemp(filepath.Join(d, "tmp"), "install.")
	}
	if err == nil {
		tmp, err = absReal(tmp)
	}
	if err != nil {
		if tmp != "" {
			os.RemoveAll(tmp)
		}
		s.warn("cannot write in %s: module '%s' stays as it is", d, name)
		return false
	}
	defer os.RemoveAll(tmp)
	// The object format of the Consent: SHA-1, also when the git config
	// of the user gives another default.
	repo := filepath.Join(tmp, "repo")
	if s.git(nil, "", nil, "init", "--quiet", "--bare", "--template=", "--object-format=sha1", repo).err != nil {
		if !s.stopped() {
			s.warn("cannot make a git repository in %s: module '%s' stays as it is", tmp, name)
		}
		return false
	}
	var got string
	realPend, err := absReal(pend)
	if err == nil {
		got, err = s.dirTree(repo, realPend)
	} else {
		err = errRead
	}
	os.RemoveAll(repo)
	switch {
	case s.stopped():
		return false
	case errors.Is(err, errRead):
		s.warn("git cannot read the files of module '%s' in %s: the pending version waits", name, pend)
		return false
	case errors.Is(err, errNotFile) || got != tree:
		s.warn("the files of module '%s' changed after you saw them; agentbox does not install them", name)
		removeFile(rec)
		os.RemoveAll(pend)
		return false
	}
	link, _ := s.Store.Link(name)
	linkDir := link.Dir
	// The link uses the directory of this tree, but with no Consent (the
	// state "no consent"): its files had no check. The checked files of
	// the pending version replace it.
	if linkDir == vdir && !s.pairOK(name, tree) {
		linkDir = ""
	}
	if linkDir != vdir && lexists(vdir) {
		err := s.Store.WithUseExclusive(func() error { return os.RemoveAll(vdir) })
		if s.stopped() {
			return false
		}
		var pathErr *os.PathError
		switch {
		case errors.Is(err, consent.ErrBusy):
			s.warn("a start that runs uses an earlier copy of this version of module '%s' in %s: the pending version waits", name, vdir)
			return false
		case err != nil && errors.As(err, &pathErr) && pathErr.Path == s.Store.UseLock():
			s.warn("cannot open %s: the pending version of module '%s' waits", s.Store.UseLock(), name)
			return false
		case err != nil:
			s.warn("cannot remove %s: the pending version of module '%s' waits", vdir, name)
			return false
		}
	}
	s.moduleRemove("git:" + name)
	if s.stopped() {
		return false
	}
	// If the link uses the directory of this tree, the pending directory
	// is not needed.
	if linkDir == vdir {
		os.RemoveAll(pend)
	}
	err = nil
	if sources.IsDir(pend) {
		err = os.Rename(pend, vdir)
	}
	ti, tc, tl := filepath.Join(tmp, "install"), filepath.Join(tmp, "consent"), filepath.Join(tmp, "link")
	if err == nil {
		err = writeRecord(ti, "URL", r["URL"], "REF", r["REF"], "SUBDIR", r["SUBDIR"], "COMMIT", commit, "TREE", tree)
	}
	if err == nil {
		err = writeRecord(tc, "MODULE", name, "URL", r["URL"], "SUBDIR", r["SUBDIR"], "TREE", tree, "COMMIT", commit)
	}
	if err == nil {
		err = os.Rename(ti, s.record(name, tree+".install"))
	}
	if err == nil {
		err = os.Rename(tc, s.record(name, tree+".consent"))
	}
	if err == nil {
		err = os.Symlink("../mcp.git.d/versions/"+name+"."+tree, tl)
	}
	if err == nil {
		err = os.Rename(tl, filepath.Join(s.linkDir(), name))
	}
	if err != nil {
		if !s.stopped() {
			s.warn("cannot install module '%s' in %s: the version before stays", name, s.home())
		}
		return false
	}
	removeFile(rec)
	removeFile(s.record(name, "skip"))
	if !s.saveIndex(name) && !s.stopped() {
		s.warn("cannot write the index of MCP module '%s': agentbox uninstall can leave its secrets", name)
	}
	link, _ = s.Store.Link(name)
	origin := s.origin(name, link.Dir, "")
	word := ""
	if again {
		word = " again"
	}
	if inList(s.ABMCP, name) {
		s.say("MCP module '%s' (from git, %s) is installed%s", name, origin, word)
	} else {
		s.say("MCP module '%s' (from git, %s) is installed%s; add it to AB_MCP to use it", name, origin, word)
	}
	return true
}

// inList is true when the list AB_MCP has the name: " $AB_MCP " has
// [ ,]<name>[ ,]. This is the rule of the install message. The removal
// uses inSetting, as the bash code did.
func inList(list, name string) bool {
	l := " " + list + " "
	for _, a := range []string{" ", ","} {
		for _, b := range []string{" ", ","} {
			if strings.Contains(l, a+name+b) {
				return true
			}
		}
	}
	return false
}

// isDirNoLink is [[ -d && ! -L ]] of bash.
func isDirNoLink(p string) bool {
	info, err := os.Lstat(p)
	return err == nil && info.IsDir()
}

// loadLinked reads the Manifest of the version that the link of <name>
// names. ok false: there is no such version, or the reader failed.
func (s *Sync) loadLinked(name string) (*manifest.Module, bool) {
	link, has := s.Store.Link(name)
	if !has || link.Dir == "" {
		return nil, false
	}
	if !sources.IsFile(filepath.Join(link.Dir, "module.toml")) {
		return nil, false
	}
	m, err := manifest.Load(os.DirFS(link.Dir), manifest.Source{Name: name, Origin: manifest.Git, Dir: link.Dir, SchemaDir: s.schemaDir()})
	if err != nil {
		return nil, false
	}
	return m, true
}

// saveIndex writes the cache index of the installed version of <name>
// (mcp_index_save). false: the Manifest has a problem, or the write
// failed.
func (s *Sync) saveIndex(name string) bool {
	m, ok := s.loadLinked(name)
	if !ok {
		return false
	}
	dir := filepath.Join(s.Cache, "modules")
	return index.Save(filepath.Join(dir, "git", name), dir+".lock", m) == nil
}
