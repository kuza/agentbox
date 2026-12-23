package release

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
)

// The files that install.sh and the switch of the version put on the host,
// for agentbox uninstall. Each function removes only a file that agentbox
// made.

// Confirm asks the question at a terminal (confirm).
func (e *Env) Confirm(question string) bool { return e.confirm(question) }

// RemoveGitGuard removes ~/.local/bin/git when it is git-guard. removed
// tells whether it did.
func (e *Env) RemoveGitGuard() (removed bool, err error) {
	have, err := os.ReadFile(e.gitGuard())
	if err != nil || !bytes.Contains(have, []byte(guardMark)) {
		return false, nil
	}
	return true, os.Remove(e.gitGuard())
}

// RemoveEnvironment removes the environment.d file when it has exactly the
// text that agentbox wrote. kept is the path of a file with another text:
// that file stays.
func (e *Env) RemoveEnvironment() (kept string, err error) {
	file := e.environment()
	info, err := os.Stat(file)
	if err != nil || !info.Mode().IsRegular() {
		return "", nil
	}
	have, err := os.ReadFile(file)
	// New lines at the end do not count, as with $(...) of bash.
	if err != nil || strings.TrimRight(string(have), "\n") != strings.TrimRight(EnvironmentContent, "\n") {
		return file, nil
	}
	return "", os.Remove(file)
}

// RemoveLinks removes the links of the agentbox command and of its bash
// completion. A file there that is no link stays.
func (e *Env) RemoveLinks() error {
	for _, link := range []string{filepath.Join(e.Home, ".local", "bin", "agentbox"), e.completion()} {
		info, err := os.Lstat(link)
		if err != nil || info.Mode()&os.ModeSymlink == 0 {
			continue
		}
		if err := os.Remove(link); err != nil {
			return err
		}
	}
	return nil
}

// RemoveInstalled removes the install directory with each installed
// version, which is read-only. removed is false when there is no such
// directory. For a link, see RemoveTop.
func (e *Env) RemoveInstalled() (removed bool, target string, err error) {
	if info, err := os.Stat(e.InstallDir); err != nil || !info.IsDir() {
		return false, "", nil
	}
	target, err = removeTop(e.InstallDir, removeTree)
	return true, target, err
}

// RemoveTop removes path and all in it, as RemoveAll. When path is a link,
// also with a slash at its end, it removes only the link. Then target is
// the directory of the link: it stays, with all its files.
func RemoveTop(path string) (target string, err error) { return removeTop(path, RemoveAll) }

func removeTop(path string, remove func(string) error) (target string, err error) {
	if err := CheckRemovable(path); err != nil {
		return "", err
	}
	target, ok := LinkTarget(path)
	if !ok {
		return "", remove(path)
	}
	// os.Remove removes a link or an empty directory, never a tree.
	return target, os.Remove(strings.TrimRight(path, "/"))
}

// LinkTarget tells whether path itself is a link, also with a slash at its
// end, and gives the place where the link goes.
func LinkTarget(path string) (target string, ok bool) {
	link := strings.TrimRight(path, "/")
	text, err := os.Readlink(link)
	if err != nil {
		return "", false
	}
	if real, err := filepath.EvalSymlinks(link); err == nil {
		text = real
	}
	return text, true
}

// RemoveAll removes path and all in it: a missing path is no error, and a
// link is removed, not followed. It refuses the paths of CheckRemovable.
func RemoveAll(path string) error {
	if err := CheckRemovable(path); err != nil {
		return err
	}
	return os.RemoveAll(path)
}

// CheckRemovable refuses the paths that "rm -rf" refuses: the root
// directory, and a path whose last part is "." or "..". For "x/..",
// os.RemoveAll removes all in the parent of x. A path can come from a
// variable of the environment. Give the path as it came: filepath.Join and
// filepath.Clean hide such a last part.
func CheckRemovable(path string) error {
	last := strings.TrimRight(path, "/")
	last = last[strings.LastIndexByte(last, '/')+1:]
	if last == "." || last == ".." {
		return errors.New("it does not remove " + path + ", because the last part of the path is '" + last + "'")
	}
	if realpathM(path) == "/" {
		return errors.New("it does not remove " + path + ", the root directory")
	}
	return nil
}
