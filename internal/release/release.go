// Package release runs "agentbox update" and "agentbox rollback": the
// installed versions of agentbox and the switch between them.
//
//	<install dir>                     default ~/.local/share/agentbox
//	  versions/<version>/             one release each, read-only
//	  current -> versions/<version>   what ~/.local/bin/agentbox runs
//	  previous                        the version before the last switch
//	  environment-written             the stamp of the environment.d file
//
// Older versions of agentbox (the bash code of lib/release.sh) read and
// write the same files, links and modes. Thus an older version can update
// to this version, and roll back from it, and this version can do the
// same with an older version. Keep each of these formats.
//
// A release is a GitHub release of AB_RELEASE_REPO (default kuza/agentbox)
// with agentbox-<version>.tar.gz and its SSH signature (.sig). An update
// is installed only if the signature verifies against
// release/allowed_signers of the version that runs now. Thus a new signing
// key becomes trusted only through a release that a trusted key signed.
//
// The package calls curl, ssh-keygen and tar, as the bash code did. Thus
// the proxy settings of curl, the signature format and the archive format
// stay the same.
package release

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/children"
)

// Namespace is the namespace of the SSH signatures of releases.
const Namespace = "agentbox-release"

var versionRE = regexp.MustCompile(`^v[0-9]+\.[0-9]+\.[0-9]+$`)

// Env is the host of a command: the paths, the settings from the
// environment, and the standard streams.
type Env struct {
	// Root is the directory of the version that runs (SCRIPT_DIR of the
	// bash scripts).
	Root string
	// Home is $HOME.
	Home string
	// InstallDir is AB_INSTALL_DIR, default <data home>/agentbox.
	InstallDir string
	// DataHome is XDG_DATA_HOME, default ~/.local/share.
	DataHome string
	// Repo is AB_RELEASE_REPO, default kuza/agentbox.
	Repo string
	// API is AB_RELEASE_API, default https://api.github.com.
	API string

	Stdin  *os.File
	Stdout io.Writer
	Stderr io.Writer

	kids *children.Children
}

// NewEnv reads the settings of the environment, with the defaults of
// lib/release.sh. An empty variable counts as not set.
func NewEnv(root string, stdin *os.File, stdout, stderr io.Writer) *Env {
	home := os.Getenv("HOME")
	data := or(os.Getenv("XDG_DATA_HOME"), home+"/.local/share")
	return &Env{
		Root:       root,
		Home:       home,
		DataHome:   data,
		InstallDir: or(os.Getenv("AB_INSTALL_DIR"), data+"/agentbox"),
		Repo:       or(os.Getenv("AB_RELEASE_REPO"), "kuza/agentbox"),
		API:        or(os.Getenv("AB_RELEASE_API"), "https://api.github.com"),
		Stdin:      stdin,
		Stdout:     stdout,
		Stderr:     stderr,
		kids:       children.New(),
	}
}

func or(v, def string) string {
	if v == "" {
		return def
	}
	return v
}

// Version gives the release version in the file VERSION of dir: the tag
// that git archive wrote into it. It gives "dev" for a clone and for a
// bad file.
func Version(dir string) string {
	b, err := os.ReadFile(filepath.Join(dir, "VERSION"))
	if err != nil {
		return "dev"
	}
	line, _, _ := strings.Cut(string(b), "\n")
	if versionRE.MatchString(line) {
		return line
	}
	return "dev"
}

// Newer tells whether the release version a is newer than b. A version
// that is not vX.Y.Z counts as the newest, as in "sort -V" of the bash
// code ("dev" sorts after each number).
func Newer(a, b string) bool {
	pa, okA := parseVersion(a)
	pb, okB := parseVersion(b)
	switch {
	case !okB:
		return false
	case !okA:
		return true
	}
	for i := range pa {
		if pa[i] != pb[i] {
			return pa[i] > pb[i]
		}
	}
	return false
}

func parseVersion(v string) ([3]uint64, bool) {
	var p [3]uint64
	if !versionRE.MatchString(v) {
		return p, false
	}
	for i, s := range strings.Split(v[1:], ".") {
		n, err := strconv.ParseUint(s, 10, 64)
		if err != nil {
			return p, false
		}
		p[i] = n
	}
	return p, true
}

// Installed tells whether the version that runs is an installed version:
// its directory is in <install dir>/versions.
func (e *Env) Installed() bool {
	return strings.HasPrefix(realpathM(e.Root), realpathM(filepath.Join(e.InstallDir, "versions"))+"/")
}

// realpathM gives the absolute path with no links, as "realpath -m": the
// part of the path that exists has no links, and the rest stays.
func realpathM(p string) string {
	abs, err := filepath.Abs(p)
	if err != nil {
		return filepath.Clean(p)
	}
	rest := ""
	for dir := abs; ; dir = filepath.Dir(dir) {
		if r, err := filepath.EvalSymlinks(dir); err == nil {
			return filepath.Join(r, rest)
		}
		if dir == "/" {
			return abs
		}
		rest = filepath.Join(filepath.Base(dir), rest)
	}
}

// errorf writes "error: <message>" to stderr, as the bash code did, and
// gives the exit status.
func (e *Env) errorf(status int, format string, args ...any) int {
	fmt.Fprintf(e.Stderr, "error: "+format+"\n", args...)
	return status
}
