package release

import (
	"os"
	"path/filepath"
	"testing"
)

// agentbox uninstall runs in tests/run.sh (test_uninstall_*). These tests
// have the cases that are not safe or not easy there.

// The root directory never goes, also through "..", or a link, and no path
// that ends in "." or "..". The test checks only the refusal: it removes
// nothing.
func TestCheckRemovable(t *testing.T) {
	dir := t.TempDir()
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink("/", link); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"/", "//", "/tmp/..", link, ".", "..", "./", "../", dir + "/x/..",
		dir + "/x/../", dir + "/x/..//", dir + "/.", dir + "/./", dir + "/missing/.."} {
		if CheckRemovable(path) == nil {
			t.Errorf("CheckRemovable(%q) gives no error", path)
		}
	}
	for _, path := range []string{dir, dir + "/", dir + "/missing", dir + "/x/../y", dir + "/..y", dir + "/y..", dir + "/..."} {
		if err := CheckRemovable(path); err != nil {
			t.Error(err)
		}
	}
}

// RemoveAll and removeTree refuse "x/..", and the files next to x stay.
func TestRemoveRefusesTheParent(t *testing.T) {
	dir := t.TempDir()
	sibling := filepath.Join(dir, "data", "sibling")
	if err := os.MkdirAll(filepath.Join(dir, "data", "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sibling, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	for _, last := range []string{"..", "../", ".", "./"} {
		for name, remove := range map[string]func(string) error{"RemoveAll": RemoveAll, "removeTree": removeTree} {
			if remove(dir+"/data/x/"+last) == nil {
				t.Errorf("%s of data/x/%s gives no error", name, last)
			}
			if _, err := os.Stat(sibling); err != nil {
				t.Fatalf("%s of data/x/%s: %v", name, last, err)
			}
		}
	}
}

// RemoveAll removes a link, and not the directory of the link.
func TestRemoveAllKeepsTheTargetOfALink(t *testing.T) {
	dir := t.TempDir()
	target, link := filepath.Join(dir, "target"), filepath.Join(dir, "link")
	if err := os.WriteFile(target, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	if err := RemoveAll(link); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(link); !os.IsNotExist(err) {
		t.Errorf("the link is there: %v", err)
	}
	if _, err := os.Stat(target); err != nil {
		t.Error(err)
	}
	if err := RemoveAll(link); err != nil {
		t.Errorf("a missing path: %v", err)
	}
}

// Only the files that agentbox wrote go.
func TestRemoveOnlyOwnFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_DATA_HOME", "")
	t.Setenv("XDG_CONFIG_HOME", "")
	e := NewEnv("", nil, nil, nil)
	write := func(path, text string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	command := filepath.Join(home, ".local", "bin", "agentbox")
	write(e.gitGuard(), "#!/bin/sh\nexec /usr/bin/git \"$@\"\n")
	write(e.environment(), EnvironmentContent+"MINE=1\n")
	write(command, "mine")
	if removed, err := e.RemoveGitGuard(); removed || err != nil {
		t.Errorf("RemoveGitGuard of your git: %v, %v", removed, err)
	}
	if kept, err := e.RemoveEnvironment(); kept != e.environment() || err != nil {
		t.Errorf("RemoveEnvironment of your file: %q, %v", kept, err)
	}
	if err := e.RemoveLinks(); err != nil {
		t.Error(err)
	}
	for _, path := range []string{e.gitGuard(), e.environment(), command} {
		if _, err := os.Stat(path); err != nil {
			t.Error(err)
		}
	}
	write(e.environment(), EnvironmentContent)
	if kept, err := e.RemoveEnvironment(); kept != "" || err != nil {
		t.Errorf("RemoveEnvironment: %q, %v", kept, err)
	}
	if _, err := os.Stat(e.environment()); !os.IsNotExist(err) {
		t.Errorf("the environment.d file is there: %v", err)
	}
}

// RemoveTop and RemoveInstalled remove a link, also with a slash at its
// end, and change nothing in its target, also no mode.
func TestRemoveTopKeepsTheTargetOfALink(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	for _, slash := range []string{"", "/", "//"} {
		for _, installed := range []bool{false, true} {
			dir := t.TempDir()
			target, link := filepath.Join(dir, "target"), filepath.Join(dir, "link")
			file := filepath.Join(target, "f")
			if err := os.Mkdir(target, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(file, nil, 0o400); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink("target", link); err != nil {
				t.Fatal(err)
			}
			var got string
			var err error
			if installed {
				e := NewEnv("", nil, nil, nil)
				e.InstallDir = link + slash
				_, got, err = e.RemoveInstalled()
			} else {
				got, err = RemoveTop(link + slash)
			}
			if want, _ := filepath.EvalSymlinks(target); got != want || err != nil {
				t.Errorf("link%s: target %q, %v, want %q", slash, got, err, want)
			}
			if _, err := os.Lstat(link); !os.IsNotExist(err) {
				t.Errorf("link%s: the link is there: %v", slash, err)
			}
			if info, err := os.Stat(file); err != nil || info.Mode().Perm() != 0o400 {
				t.Errorf("link%s: the file in the target: %v, %v", slash, info, err)
			}
		}
	}
	dir := filepath.Join(t.TempDir(), "dir")
	if err := os.MkdirAll(filepath.Join(dir, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if target, err := RemoveTop(dir + "/"); target != "" || err != nil {
		t.Errorf("a directory: %q, %v", target, err)
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Errorf("the directory is there: %v", err)
	}
}
