package gitsource

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/sources"
)

// Fetch modes (mcp_git_fetch).
const (
	// fetchNew: no installed version with a valid Consent.
	fetchNew = ""
	// fetchUpdate: the Module has an installed version with a valid
	// Consent. The same tree changes only the records (sameTree).
	fetchUpdate = "update"
	// fetchCheck: the update check. First a clone of the head only, with
	// no file contents, for the tree of the subdir.
	fetchCheck = "check"
)

// fetch fetches the Module <name> from src into its pending directory,
// and writes the pending record (mcp_git_fetch). With <commit>, it
// fetches that commit in place of src.Ref, and the record keeps src.Ref.
// Nothing runs from the files. The caller holds the write lock. The work
// is in a temporary directory in mcp.git.d/tmp/. fetch removes it at the
// end, also after a failure or a signal. ok false: a failure, with a
// warning, or a signal.
func (s *Sync) fetch(name string, src Source, commit, mode string) bool {
	tmpRoot := filepath.Join(s.data(), "tmp")
	var tmp string
	err := os.MkdirAll(tmpRoot, 0o777)
	if err == nil {
		err = os.MkdirAll(filepath.Join(s.data(), "pending"), 0o777)
	}
	if err == nil {
		err = os.MkdirAll(filepath.Join(s.data(), "records"), 0o777)
	}
	if err == nil {
		tmp, err = os.MkdirTemp(tmpRoot, "fetch.")
	}
	if err == nil {
		// git runs in /: the paths that it gets are absolute.
		tmp, err = absReal(tmp)
	}
	if err != nil {
		if tmp != "" {
			os.RemoveAll(tmp)
		}
		s.warn("cannot write in %s: module '%s' stays as it is", s.data(), name)
		return false
	}
	defer os.RemoveAll(tmp)
	return s.fetchIn(name, src, tmp, commit, mode)
}

// absReal gives the absolute path of p with no links (realpath).
func absReal(p string) (string, error) {
	a, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	return filepath.EvalSymlinks(a)
}

// fetchIn does the work of fetch in the directory <tmp>
// (mcp_git_fetch_in).
func (s *Sync) fetchIn(name string, src Source, tmp, commitArg, mode string) bool {
	repo := filepath.Join(tmp, "repo")
	ref := src.Ref
	if commitArg != "" {
		ref = commitArg
	}
	sub := src.Subdir
	url := shown(src.URL, -1)
	args := []string{"clone", "--bare", "--quiet", "--template="}
	if mode == fetchCheck {
		args = append(args, "--depth=1", "--filter=blob:none")
		s.say("MCP module '%s': agentbox looks for a new version at %s", name, url)
	} else {
		s.say("MCP module '%s': git clone %s", name, url)
	}
	args = append(args, "--", src.URL, repo)
	errFile, err := os.Create(filepath.Join(tmp, "err"))
	if err != nil {
		s.warn("cannot write in %s: module '%s' stays as it is", tmp, name)
		return false
	}
	res := s.gitRun(nil, "", errFile, false, args)
	errFile.Close()
	if res.err == errStopped {
		return false
	}
	if res.err != nil {
		text, _ := os.ReadFile(filepath.Join(tmp, "err"))
		why := cloneError(string(text))
		switch {
		case strings.Contains(string(text), "fsck error"):
			s.warn("%s: the check of the git objects refused the repository (%s); agentbox does not install module '%s'", url, why, name)
		case res.err == errTimeout:
			s.warn("the clone of %s took longer than %d seconds: module '%s' stays as it is", url, int(GitTimeout.Seconds()), name)
		default:
			// No network, no access, or a URL with no repository: the
			// git error tells which.
			if why != "" {
				s.warn("git cannot clone %s (%s): module '%s' stays as it is", url, why, name)
			} else {
				s.warn("git cannot clone %s: module '%s' stays as it is", url, name)
			}
			if !strings.HasPrefix(src.URL, "https://") {
				s.warn("agentbox runs git with no terminal: an ssh key with a passphrase must be in an ssh agent (ssh-add), " +
					"and a new host must be in ~/.ssh/known_hosts (ssh to it one time)")
			}
		}
		return false
	}
	// A SHA-256 repository clones with no error.
	format, _ := s.git(nil, repo, nil, "rev-parse", "--show-object-format").line()
	if s.stopped() {
		return false
	}
	if format != "sha1" {
		if format == "sha256" {
			s.warn("%s: the repository uses SHA-256 object ids; agentbox supports only SHA-1 repositories (module '%s')", url, name)
		} else {
			s.warn("%s: cannot read the object format of the repository: module '%s' stays as it is", url, name)
		}
		return false
	}
	commit := s.resolve(repo, ref)
	if s.stopped() {
		return false
	}
	if !idRE.MatchString(commit) {
		if ref == "" {
			s.warn("%s: the repository has no commit: module '%s' stays as it is", url, name)
		} else {
			s.warn("%s has no branch, tag or commit '%s': module '%s' stays as it is", url, shown(ref, -1), name)
		}
		return false
	}
	tree, _ := s.git(nil, repo, nil, "rev-parse", "--verify", "--quiet", commit+"^{tree}").line()
	// The subdir: each part is a directory, not a symbolic link.
	path := ""
	if sub != "" {
		for _, part := range strings.Split(sub, "/") {
			if path != "" {
				path += "/"
			}
			path += part
			emode, id := s.entry(repo, tree, part)
			if s.stopped() {
				return false
			}
			switch emode {
			case "040000":
				tree = id
			case "120000":
				s.warn("%s: the module has a symbolic link at %s; agentbox does not install module '%s'", url, path, name)
				return false
			default:
				s.warn("%s: the repository has no directory %s (commit %s): module '%s' stays as it is", url, path, short(commit), name)
				return false
			}
		}
	}
	if mode == fetchCheck && treeOK(tree) {
		// The tree of a version on disk had the tree check already.
		same, ok := s.sameTree(name, src, tmp, commit, tree, true)
		if !ok {
			s.warn("cannot write the records of module '%s' in %s: it stays as it is", name, s.data())
			return false
		}
		if same {
			return true
		}
		s.say("MCP module '%s': commit %s is a new version", name, short(commit))
		os.RemoveAll(repo)
		os.Remove(filepath.Join(tmp, "err"))
		return s.fetchIn(name, src, tmp, commit, fetchUpdate)
	}
	var list []byte
	if treeOK(tree) {
		r := s.git(nil, repo, nil, "ls-tree", "-r", "-t", "-z", tree)
		if r.err == nil {
			list = r.out
		} else {
			tree = ""
		}
	}
	if s.stopped() {
		return false
	}
	if !treeOK(tree) {
		s.warn("%s: cannot read the tree of commit %s: module '%s' stays as it is", url, short(commit), name)
		return false
	}
	// The check of the tree, before agentbox shows a path or writes a file.
	entries, hasTOML, why, bad := s.treeCheck(repo, tree, list)
	if s.stopped() {
		return false
	}
	if why != "" {
		at := bad
		if sub != "" {
			at = sub + "/" + bad
		}
		if at == "" {
			at = "/"
		}
		at = shown(at, -1)
		why = shown(why, -1)
		if w, ok := strings.CutPrefix(why, "in the directory: "); ok {
			s.warn("%s: the module has %s in the directory %s; agentbox does not install module '%s'", url, w, at, name)
		} else {
			s.warn("%s: the module has %s at %s; agentbox does not install module '%s'", url, why, at, name)
		}
		return false
	}
	if !hasTOML {
		at := sub
		if at == "" {
			at = "/"
		}
		s.warn("%s: the module has no module.toml at %s; agentbox does not install module '%s'", url, at, name)
		return false
	}
	same, ok := s.sameTree(name, src, tmp, commit, tree, mode != fetchNew)
	if !ok {
		s.warn("cannot write the records of module '%s' in %s: it stays as it is", name, s.data())
		return false
	}
	if same {
		return true
	}
	// The files from the git objects, with no filter. No .git.
	files := filepath.Join(tmp, "files")
	if err := os.Mkdir(files, 0o777); err != nil {
		s.warn("cannot write in %s: module '%s' stays as it is", tmp, name)
		return false
	}
	if !s.writeFiles(repo, files, entries) {
		if !s.stopped() {
			s.warn("cannot write the files of module '%s' in %s: it stays as it is", name, tmp)
		}
		return false
	}
	// The pending version: the directory, then the record. A directory
	// with no record is not a pending version.
	pend := s.pendingDir(name)
	rec := s.record(name, "pending")
	tmpRec := filepath.Join(tmp, "record")
	err = writeRecord(tmpRec, "URL", src.URL, "REF", src.Ref, "SUBDIR", sub, "COMMIT", commit, "TREE", tree)
	if err == nil {
		err = removeFile(rec)
	}
	if err == nil {
		err = os.RemoveAll(pend)
	}
	if err == nil {
		err = os.Rename(files, pend)
	}
	if err == nil {
		err = os.Rename(tmpRec, rec)
	}
	if err != nil {
		s.warn("cannot write the pending version of module '%s' in %s: it stays as it is", name, s.data())
		return false
	}
	return true
}

// removeFile removes a file: no error when it does not exist (rm -f).
func removeFile(p string) error {
	if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// cloneError gives the reason of a failed clone from its stderr: the first
// line that starts with "error: ", else the last line that is not empty,
// at most 200 characters.
func cloneError(text string) string {
	lines := strings.Split(text, "\n")
	err := ""
	for _, l := range lines {
		if strings.HasPrefix(l, "error: ") {
			err = l
			break
		}
	}
	if err == "" {
		for i := len(lines) - 1; i >= 0; i-- {
			if strings.TrimLeft(lines[i], " ") != "" {
				err = lines[i]
				break
			}
		}
	}
	return shown(err, 200)
}

// hexPartRE matches a part of a commit id.
var hexPartRE = regexp.MustCompile(`^[0-9a-f]{4,39}$`)

// resolve gives the commit of ref in repo: the default branch, or the ref
// as a branch, a tag or a commit. A full commit id is the commit itself,
// not a branch with that name. A commit that no branch or tag has comes
// with a second fetch, if the remote gives it. "" when there is none.
func (s *Sync) resolve(repo, ref string) string {
	parse := func(r string) (string, bool) {
		return s.git(nil, repo, nil, "rev-parse", "--verify", "--quiet", r+"^{commit}").line()
	}
	switch {
	case ref == "":
		c, _ := parse("HEAD")
		return c
	case idRE.MatchString(ref):
		if c, ok := parse(ref); ok {
			return c
		}
		if s.stopped() || s.git(nil, repo, nil, "fetch", "--quiet", "origin", ref).err != nil {
			return ""
		}
		c, _ := parse(ref)
		return c
	case s.git(nil, "", nil, "check-ref-format", "refs/heads/"+ref).err == nil:
		if c, ok := parse("refs/heads/" + ref); ok {
			return c
		}
		if c, ok := parse("refs/tags/" + ref); ok {
			return c
		}
		if hexPartRE.MatchString(ref) {
			c, _ := parse(ref)
			return c
		}
	}
	return ""
}

// entry gives the mode and the id of the entry <name> of the tree <tree>
// (mcp_git_entry). Empty when there is no such entry.
func (s *Sync) entry(repo, tree, name string) (mode, id string) {
	r := s.git(nil, repo, nil, "ls-tree", "-z", tree)
	for _, line := range bytes.Split(r.out, []byte{0}) {
		meta, path, ok := strings.Cut(string(line), "\t")
		if !ok || path != name {
			continue
		}
		f := strings.Fields(meta)
		if len(f) != 3 {
			return "", ""
		}
		return f[0], f[2]
	}
	return "", ""
}

// treeEntry is an entry of "git ls-tree -r -t -z".
type treeEntry struct {
	mode, id, path string
}

// treeCheck checks the tree (mcp_git_tree_check). list is the output of
// "git ls-tree -r -t -z <tree>". A refused tree gives why, the reason, and
// bad, the path of the entry. It refuses:
//   - a name ".", ".." or "", in each part of a path;
//   - the names ".git", "HEAD", "commondir" and "gitdir", in each letter
//     case;
//   - two entries with one path;
//   - a symbolic link, a submodule, and each mode other than 100644,
//     100755 and 040000.
//
// ls-tree shows an odd file mode (100664) as 100644. Thus the check also
// makes each tree again from its entries (git mktree), and refuses a tree
// that does not get its own id. Then bad is the path of that tree, and
// why starts with "in the directory: ". hasTOML is true when the tree has
// the file module.toml.
func (s *Sync) treeCheck(repo, tree string, list []byte) (entries []treeEntry, hasTOML bool, why, bad string) {
	seen := map[string]bool{}
	trees := []string{tree}
	treePaths := []string{""}
	for _, line := range bytes.Split(list, []byte{0}) {
		if len(line) == 0 {
			continue
		}
		meta, path, _ := strings.Cut(string(line), "\t")
		mode, _, _ := strings.Cut(meta, " ")
		id := meta[strings.LastIndex(meta, " ")+1:]
		for _, part := range strings.Split(path, "/") {
			switch part {
			case "":
				return nil, false, "an empty name", path
			case ".", "..":
				return nil, false, "the name '" + part + "'", path
			}
			switch sources.ASCIILower(part) {
			case ".git", "head", "commondir", "gitdir":
				return nil, false, "the name '" + part + "', which git uses", path
			}
		}
		if seen[path] {
			return nil, false, "two entries with one path", path
		}
		seen[path] = true
		switch mode {
		case "100644", "100755":
			if path == "module.toml" {
				hasTOML = true
			}
		case "040000":
			trees = append(trees, id)
			treePaths = append(treePaths, path)
		case "120000":
			return nil, false, "a symbolic link", path
		case "160000":
			return nil, false, "a submodule", path
		default:
			return nil, false, "the file mode " + mode, path
		}
		entries = append(entries, treeEntry{mode: mode, id: id, path: path})
	}
	for i, t := range trees {
		ls := s.git(nil, repo, nil, "ls-tree", "-z", t)
		got := ""
		if ls.err == nil {
			got, _ = s.git(ls.out, repo, nil, "mktree", "-z").line()
		}
		if s.stopped() {
			return nil, false, "", ""
		}
		if got != t {
			return nil, false, "in the directory: an entry with an odd file mode or order", treePaths[i]
		}
	}
	return entries, hasTOML, "", ""
}

// writeFiles writes the files of the entries into dir, from the git
// objects with no filter. One git cat-file reads all the blobs.
func (s *Sync) writeFiles(repo, dir string, entries []treeEntry) bool {
	var ids bytes.Buffer
	for _, e := range entries {
		switch e.mode {
		case "040000":
			if err := os.MkdirAll(filepath.Join(dir, e.path), 0o777); err != nil {
				return false
			}
		default:
			ids.WriteString(e.id + "\n")
		}
	}
	if ids.Len() == 0 {
		return true
	}
	r := s.git(ids.Bytes(), repo, nil, "cat-file", "--batch")
	if r.err != nil {
		return false
	}
	out := bufio.NewReader(bytes.NewReader(r.out))
	for _, e := range entries {
		if e.mode == "040000" {
			continue
		}
		data, err := batchObject(out, e.id)
		if err != nil {
			return false
		}
		path := filepath.Join(dir, e.path)
		if err := os.WriteFile(path, data, 0o666); err != nil {
			return false
		}
		perm := os.FileMode(0o644)
		if e.mode == "100755" {
			perm = 0o755
		}
		if err := os.Chmod(path, perm); err != nil {
			return false
		}
	}
	return true
}

// batchObject reads one blob of the output of "git cat-file --batch".
func batchObject(r *bufio.Reader, id string) ([]byte, error) {
	head, err := r.ReadString('\n')
	if err != nil {
		return nil, err
	}
	f := strings.Fields(head)
	if len(f) != 3 || f[0] != id || f[1] != "blob" {
		return nil, fmt.Errorf("git cat-file: %q", strings.TrimSpace(head))
	}
	size, err := strconv.Atoi(f[2])
	if err != nil {
		return nil, err
	}
	data := make([]byte, size+1)
	if _, err := io.ReadFull(r, data); err != nil {
		return nil, err
	}
	return data[:size], nil
}

// sameTree handles a fetch that gave <commit> with the tree <tree>
// (mcp_git_same_tree). A version can have that tree and the same URL and
// SUBDIR, with a Consent or as a pending version. Then the files are on
// disk already, same is true, and only the records change:
//   - With update: the tree of the installed version. The new COMMIT and
//     REF go into its install record, and the new COMMIT into its consent
//     record. agentbox asks nothing. A pending version goes: the source
//     names the installed version.
//   - The tree of the waiting pending version: the new COMMIT and REF go
//     into the pending record. The pending directory stays.
//
// Else same is false, and nothing changes. The records are written in
// <tmp> first. ok false: a record cannot be written.
func (s *Sync) sameTree(name string, src Source, tmp, commit, tree string, update bool) (same, ok bool) {
	inst := s.record(name, tree+".install")
	if update {
		if lt, has := s.linkTree(name); has && lt == tree && s.pairOK(name, tree) {
			if o, read := consent.ReadRecord(inst); read && o["URL"] == src.URL && o["SUBDIR"] == src.Subdir {
				// No message when nothing changes: the update check finds
				// the installed commit again, and no pending version waits.
				quiet := o["COMMIT"] == commit && o["REF"] == src.Ref &&
					!sources.Exists(s.record(name, "pending")) && !sources.Exists(s.pendingDir(name))
				ti, tc := filepath.Join(tmp, "install"), filepath.Join(tmp, "consent")
				if writeRecord(ti, "URL", src.URL, "REF", src.Ref, "SUBDIR", src.Subdir, "COMMIT", commit, "TREE", tree) != nil ||
					writeRecord(tc, "MODULE", name, "URL", src.URL, "SUBDIR", src.Subdir, "TREE", tree, "COMMIT", commit) != nil ||
					os.Rename(ti, inst) != nil || os.Rename(tc, s.record(name, tree+".consent")) != nil ||
					removeFile(s.record(name, "pending")) != nil || os.RemoveAll(s.pendingDir(name)) != nil {
					return true, false
				}
				if !quiet {
					s.say("MCP module '%s': commit %s has the files of the installed version; agentbox records it and asks nothing", name, short(commit))
				}
				return true, true
			}
		}
	}
	if s.hasPending(name) && !isLink(s.pendingDir(name)) {
		if o, read := consent.ReadRecord(s.record(name, "pending")); read && o["TREE"] == tree && o["URL"] == src.URL && o["SUBDIR"] == src.Subdir {
			tr := filepath.Join(tmp, "record")
			if writeRecord(tr, "URL", src.URL, "REF", src.Ref, "SUBDIR", src.Subdir, "COMMIT", commit, "TREE", tree) != nil ||
				os.Rename(tr, s.record(name, "pending")) != nil {
				return true, false
			}
			return true, true
		}
	}
	return false, true
}
