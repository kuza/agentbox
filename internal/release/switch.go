package release

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
)

// guardMark is in git-guard. A ~/.local/bin/git with it is the copy of
// git-guard that agentbox keeps current.
const guardMark = "agentbox git-guard"

// EnvironmentContent is the text of ~/.config/environment.d/agentbox.conf.
// It must stay the same as release_environment_content of lib/release.sh:
// install.sh writes the file with the bash code, and agentbox uninstall
// removes the file only when it has this text.
const EnvironmentContent = `# agentbox: git-guard (~/.local/bin/git) ahead of the system git, for every
# program of the login session (README, Git on the host). Remove this file
# to do without; agentbox does not write it again.
PATH=$HOME/.local/bin:$PATH
# No repository config can switch on core.fsmonitor, even for a program that
# calls /usr/bin/git directly. Replaces GIT_CONFIG_* entries of your own set
# in an earlier environment.d file.
GIT_CONFIG_COUNT=1
GIT_CONFIG_KEY_0=core.fsmonitor
GIT_CONFIG_VALUE_0=false
`

func (e *Env) current() string     { return filepath.Join(e.InstallDir, "current") }
func (e *Env) gitGuard() string    { return filepath.Join(e.Home, ".local", "bin", "git") }
func (e *Env) environment() string { return e.Home + "/.config/environment.d/agentbox.conf" }
func (e *Env) completion() string {
	return e.DataHome + "/bash-completion/completions/agentbox"
}

// Switch makes the installed version the current one, as release_switch
// of lib/release.sh. The link current gets the relative target
// versions/<version>, through a new link and a rename. The file previous
// gets the version before, when it is another version. Then the copy of
// git-guard, the completion link and the environment.d file follow the
// new version.
func (e *Env) Switch(version string) error {
	cur := e.current()
	old := ""
	if target, err := os.Readlink(cur); err == nil {
		old = filepath.Base(target)
	}
	tmp := cur + ".tmp"
	if err := os.Remove(tmp); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if err := os.Symlink("versions/"+version, tmp); err != nil {
		return err
	}
	if err := os.Rename(tmp, cur); err != nil {
		return err
	}
	if old != "" && old != version {
		if err := os.WriteFile(filepath.Join(e.InstallDir, "previous"), []byte(old+"\n"), 0o666); err != nil {
			return err
		}
	}
	if err := e.syncGitGuard(); err != nil {
		return err
	}
	if err := e.SyncCompletion(); err != nil {
		return err
	}
	e.SyncEnvironment()
	fmt.Fprintf(e.Stdout, "agentbox: now %s\n", version)
	return nil
}

// syncGitGuard replaces the copy of git-guard in ~/.local/bin/git with the
// git-guard of the current version, when the copy is git-guard and
// differs. Another git there stays.
func (e *Env) syncGitGuard() error {
	guard := e.gitGuard()
	have, err := os.ReadFile(guard)
	if err != nil || !bytes.Contains(have, []byte(guardMark)) {
		return nil
	}
	want, err := os.ReadFile(filepath.Join(e.current(), "git-guard"))
	if err != nil {
		return err
	}
	if bytes.Equal(have, want) {
		return nil
	}
	// A new file and a rename: git is never half written. The rename
	// replaces a link too, as "install" did.
	tmp := guard + ".agentbox-tmp"
	if err := os.WriteFile(tmp, want, 0o700); err != nil {
		os.Remove(tmp)
		return err
	}
	if err := os.Chmod(tmp, 0o755); err != nil {
		os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, guard); err != nil {
		os.Remove(tmp)
		return err
	}
	fmt.Fprintf(e.Stdout, "agentbox: updated git-guard in %s\n", guard)
	return nil
}

// SyncCompletion links the bash completion of the current version into
// the directory of bash-completion for your own completions. A file of
// yours there stays.
func (e *Env) SyncCompletion() error {
	link := e.completion()
	target := e.InstallDir + "/current/completions/agentbox.bash"
	info, err := os.Lstat(link)
	if err == nil && info.Mode()&fs.ModeSymlink == 0 {
		return nil
	}
	if have, err := os.Readlink(link); err == nil && have == target {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(link), 0o777); err != nil {
		return err
	}
	tmp := link + ".agentbox-tmp"
	os.Remove(tmp)
	if err := os.Symlink(target, tmp); err != nil {
		return err
	}
	return os.Rename(tmp, link)
}

// SyncEnvironment writes ~/.config/environment.d/agentbox.conf one time
// for each installation, when git-guard is in ~/.local/bin/git. The stamp
// environment-written in the install directory records the try. Thus a
// file that you delete stays deleted, and a file or link of yours is
// never changed. A failure is a warning only.
func (e *Env) SyncEnvironment() {
	stamp := filepath.Join(e.InstallDir, "environment-written")
	if _, err := os.Stat(stamp); err == nil {
		return
	}
	file := e.environment()
	if _, err := os.Lstat(file); err == nil {
		touch(stamp)
		return
	}
	guard, err := os.ReadFile(e.gitGuard())
	if err != nil || !bytes.Contains(guard, []byte(guardMark)) {
		return
	}
	// One try, one warning at most.
	touch(stamp)
	tmp := file + ".tmp"
	err = os.MkdirAll(filepath.Dir(file), 0o777)
	if err == nil {
		err = os.WriteFile(tmp, []byte(EnvironmentContent), 0o666)
	}
	if err == nil {
		err = os.Rename(tmp, file)
	}
	if err != nil {
		os.Remove(tmp)
		fmt.Fprintf(e.Stderr, "agentbox: warning: could not write %s; put ~/.local/bin first in PATH"+
			" yourself (README, Git on the host)\n", file)
		return
	}
	fmt.Fprintf(e.Stderr, "agentbox: wrote %s; log out and back in, then check that"+
		" 'command -v git' prints ~/.local/bin/git (README, Git on the host)\n", file)
}

// touch makes the file if it is missing, as "touch" with no error.
func touch(file string) {
	if f, err := os.OpenFile(file, os.O_WRONLY|os.O_CREATE, 0o666); err == nil {
		f.Close()
	}
}

// SyncAtStart is the work of each command of an installed version, before
// the command: the completion link and the environment.d file, which an
// update by an older version did not make.
func (e *Env) SyncAtStart() {
	if !e.Installed() {
		return
	}
	_ = e.SyncCompletion()
	e.SyncEnvironment()
}

// Rollback switches back to the version in the file previous, and gives
// the exit status.
func (e *Env) Rollback() int {
	b, err := os.ReadFile(filepath.Join(e.InstallDir, "previous"))
	prev := trimNewlines(b)
	if err != nil || (!versionRE.MatchString(prev) && prev != "dev") {
		return e.errorf(1, "no previous version to go back to")
	}
	if info, err := os.Stat(filepath.Join(e.InstallDir, "versions", prev)); err != nil || !info.IsDir() {
		return e.errorf(1, "no previous version to go back to")
	}
	if err := e.Switch(prev); err != nil {
		return e.errorf(1, "cannot switch to %s: %v", prev, err)
	}
	return 0
}
