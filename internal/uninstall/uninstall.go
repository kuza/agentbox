// Package uninstall runs "agentbox uninstall": it removes what agentbox put
// on this host.
//
//	agentbox uninstall              shows the list and asks; asks separately
//	                                about the Podman Secrets, your files and
//	                                the images of the Modules from git
//	agentbox uninstall --yes        no questions; keeps these three
//	agentbox uninstall --yes --all  removes these three too
//
// It never deletes by a pattern of names. It removes:
//
//   - the containers with an owner mark (the labels of marks) and a name
//     ab-*, also of open sessions;
//   - the networks with the owner mark of a Module (agentbox.module) and a
//     name ab-*;
//   - the other networks and the volumes: they have no mark. Thus it
//     removes the exact names that agentbox makes (coreNetworks,
//     coreVolumes), and the ab-* ones that a container with a mark uses;
//   - the host services with the mark in their description;
//   - the images of agentbox and of the Modules by their exact names, and
//     the images with the label agentbox.build;
//   - the Secrets that agentbox makes or that a Module names (names.go);
//   - the cache, git-guard, the environment.d file, the command with its
//     completion, and the installed versions.
//
// A container, network or volume with a name ab-* that it cannot find in
// this way stays, and uninstall names it. A Secret that it cannot give to
// a Module stays too, and uninstall lists it.
package uninstall

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/release"
)

// The images of agentbox itself (lib/config.sh).
var coreImages = []string{"localhost/agentbox", "localhost/agentbox-squid", "docker.io/library/nginx:alpine"}

// coreSecrets are the Secrets of agentbox itself.
var coreSecrets = []string{"claude_oauth", "openai_api_key", "llm_openai_caller"}

// coreNetworks are the networks that agentbox and its shared Modules make
// (lib/sidecars.sh, lib/services.sh, lib/forward.sh, mcp/woodpecker). The
// network ab-fwd-<key> of a repository comes from its sidecars.
var coreNetworks = []string{"ab-internal", "ab-egress", "ab-services", "ab-forward", "ab-mcp-woodpecker"}

// coreVolumes are the volumes that agentbox and its shared Modules make
// (lib/agent.sh, lib/session.sh, lib/trivy.sh, lib/sidecars.sh,
// mcp/tabularis). No version since v0.1.0 made another one.
var coreVolumes = []string{"ab-claude-home", "ab-pi-home", "ab-shell-home", "ab-claude-tools", "ab-pi-tools",
	"ab-cache", "ab-go", "ab-trivy", "ab-llm-local-sock", "ab-mcp-tabularis-sock"}

// marks are the labels with which agentbox marks a container: a sidecar
// (start_sidecar), and a session (session_exec). An image that you made
// from such a container (podman commit) keeps the label, and your
// containers of that image have it too. Thus a mark counts only with a
// name of agentbox (ours).
var marks = []string{"agentbox.config", "agentbox.module", "agentbox.repo"}

// stamps are the files next to the cache directory (check-updates.sh,
// lib/agent.sh and lib/trivy.sh).
var stamps = []string{"agentbox.updates.checked", "agentbox.claude.updated", "agentbox.pi.updated", "agentbox.trivy.updated"}

// unitMark starts the description of each host service (start_host_unit).
const unitMark = "agentbox host service "

// Paths are the places that uninstall reads and removes.
type Paths struct {
	// Root is the directory of agentbox: the shared Modules, the schemas.
	Root string
	// Home is the directory of your files (AB_HOME_DIR).
	Home string
	// CacheHome is XDG_CACHE_HOME, default ~/.cache. The cache is the
	// directory agentbox in it.
	CacheHome string
	// ConfigFile is the settings file, and ConfigOld the settings file of
	// v0.1.x.
	ConfigFile, ConfigOld string
}

// cache does not clean the path: for a link x, "x/.." is another directory
// than the path that filepath.Join gives.
func (p Paths) cache() string { return p.CacheHome + "/agentbox" }

// Uninstall is one run of the command.
type Uninstall struct {
	paths     Paths
	env       *release.Env
	out, errw io.Writer
	kids      *children.Children
	engine    *manifest.Engine
	config    *config // settings reads it
}

// New gives a run with the places p and the installation env. The
// questions go to the terminal of env.
func New(p Paths, env *release.Env, out, errw io.Writer) *Uninstall {
	return &Uninstall{paths: p, env: env, out: out, errw: errw, kids: children.New(),
		engine: manifest.New(manifest.Deps{Host: manifest.OSHost{}})}
}

func (u *Uninstall) say(format string, a ...any) { fmt.Fprintf(u.out, format+"\n", a...) }
func (u *Uninstall) note(format string, a ...any) {
	fmt.Fprintf(u.errw, "agentbox: "+format+"\n", a...)
}

// Run runs "agentbox uninstall <args>" and gives the exit status: 2 for an
// unknown option, 1 when it refuses a path (then it removes nothing) or
// cannot remove a file or directory (it stops there), else 0.
func (u *Uninstall) Run(args []string) int {
	yes, all := false, false
	for _, a := range args {
		switch a {
		case "--yes":
			yes = true
		case "--all":
			all = true
		default:
			fmt.Fprintf(u.errw, "error: unknown option '%s' (agentbox uninstall [--yes] [--all])\n", a)
			return 2
		}
	}
	home := u.paths.Home
	// Before each removal: a refused path leaves all in place.
	for _, path := range []string{u.paths.cache(), u.env.InstallDir, home} {
		if err := release.CheckRemovable(path); err != nil {
			fmt.Fprintf(u.errw, "error: agentbox uninstall removes nothing: %v\n", err)
			return 1
		}
	}
	defer u.kids.OnSignal()()

	u.say("agentbox uninstall removes:")
	u.say("  the containers, volumes and networks of agentbox, ab-* (open sessions end; Claude Code")
	u.say("    and pi logins, session history and caches go with the volumes)")
	u.say("  host services of MCP modules (systemd user services agentbox-*)")
	u.say("  images: localhost/agentbox and the sidecar images")
	u.say("  %s and its stamps", u.paths.cache())
	u.say("  git-guard (~/.local/bin/git), ~/.config/environment.d/agentbox.conf")
	u.say("  ~/.local/bin/agentbox, its bash completion and %s", u.env.InstallDir)
	if all {
		u.say("  --all: the Podman secrets agentbox uses (tokens), and your files in %s", home)
		u.say("    (config.toml, env/ with passwords, skills, modules from git)")
	}
	// Before the questions: the list shows them.
	gitImages := u.gitImages()
	if len(gitImages) > 0 {
		switch {
		case all:
			u.say("  --all: the images of modules from git:")
		case yes:
			u.say("  not removed: --yes keeps the images of modules from git:")
		default:
			u.say("  only after a separate question: the images of modules from git:")
		}
		for _, img := range gitImages {
			u.say("    %s", img)
		}
	}
	ask := func(question string) bool { return u.env.Confirm("agentbox: " + question + " [y/N] ") }
	if !yes && !ask("remove all this?") {
		u.say("agentbox: nothing removed")
		return 0
	}
	// --all answers yes, and --yes alone answers no.
	also := func(question string) bool { return all || !yes && ask(question) }
	secretsToo := also("also the Podman secrets (tokens) agentbox uses?")
	filesToo := also("also your files in " + home + " (config.toml, env/ with passwords, skills, modules from git)?")
	gitImagesToo := len(gitImages) > 0 &&
		also("also the images of modules from git above (you can also use such an image for other work)?")

	u.removeUnits()
	u.removePodman()
	u.removeImages()
	if gitImagesToo {
		u.rmi(gitImages)
	} else if len(gitImages) > 0 {
		u.say("kept the images of modules from git: %s", strings.Join(gitImages, " "))
	}
	u.namePins(gitImages)
	if secretsToo {
		u.removeSecrets()
	}
	if err := u.removeFiles(secretsToo, filesToo); err != nil {
		fmt.Fprintf(u.errw, "error: agentbox uninstall stops: %v\n", err)
		return 1
	}
	u.say("agentbox: uninstalled. Settings from environment.d last until you log in again.")
	return 0
}

// --- Podman and systemd --------------------------------------------------------

// lines runs a program with its errors hidden, and gives the lines of its
// output. A failure gives the lines that came.
func (u *Uninstall) lines(name string, args ...string) []string {
	out, _ := u.kids.Output(u.kids.Command(name, args...))
	return strings.FieldsFunc(string(out), func(r rune) bool { return r == '\n' })
}

// quiet runs a program with no output. true: status 0.
func (u *Uninstall) quiet(name string, args ...string) bool {
	return u.kids.Run(u.kids.Command(name, args...)) == nil
}

// podman runs podman with its errors on stderr. true: status 0.
func (u *Uninstall) podman(args ...string) bool {
	cmd := u.kids.Command("podman", args...)
	cmd.Stderr = u.errw
	return u.kids.Run(cmd) == nil
}

// names gives the first word of each line.
func names(lines []string) []string {
	var out []string
	for _, l := range lines {
		if f := strings.Fields(l); len(f) > 0 {
			out = append(out, f[0])
		}
	}
	return out
}

// removeUnits stops the host services that agentbox started: the mark is
// in the description. A unit of yours with such a name stays.
func (u *Uninstall) removeUnits() {
	if _, err := exec.LookPath("systemctl"); err != nil {
		return
	}
	for _, unit := range names(u.lines("systemctl", "--user", "list-units", "--all", "--plain", "--no-legend", "agentbox-*.service")) {
		desc := strings.Join(u.lines("systemctl", "--user", "show", "-p", "Description", "--value", unit), "\n")
		if strings.HasPrefix(desc, unitMark) && u.quiet("systemctl", "--user", "stop", unit) {
			u.say("stopped host service %s", unit)
		}
	}
}

// ours is true for a name that agentbox uses for its own containers,
// networks and volumes. The name alone never removes one.
func ours(name string) bool { return strings.HasPrefix(name, "ab-") }

// removePodman removes the containers, the networks and the volumes. The
// containers go first: a network or a volume in use cannot go.
func (u *Uninstall) removePodman() {
	marked := map[string]bool{}
	for _, m := range marks {
		for _, c := range names(u.lines("podman", "ps", "-a", "--filter", "label="+m, "--format", "{{.Names}}")) {
			marked[c] = true
		}
	}
	var containers, unmarked, foreign []string
	for _, c := range names(u.lines("podman", "ps", "-a", "--format", "{{.Names}}")) {
		switch {
		case marked[c] && ours(c):
			containers = append(containers, c)
		case marked[c]:
			foreign = append(foreign, c)
		case ours(c):
			unmarked = append(unmarked, c)
		}
	}
	networks, volumes := u.used(containers)
	for _, n := range names(u.lines("podman", "network", "ls", "--filter", "label=agentbox.module", "--format", "{{.Name}}")) {
		networks[n] = ours(n)
	}
	for _, c := range containers {
		if u.podman("rm", "-f", "-v", c) {
			u.say("removed container %s", c)
		}
	}
	for _, c := range foreign {
		u.say("kept container %s: it has a mark of agentbox, but no name ab-*. If you do not need it, remove it: podman rm -f %s", c, c)
	}
	for _, c := range unmarked {
		u.say("kept container %s: it has no mark of agentbox. If you do not need it, remove it: podman rm -f %s", c, c)
	}
	for _, n := range names(u.lines("podman", "network", "ls", "--format", "{{.Name}}")) {
		switch {
		case slices.Contains(coreNetworks, n) || networks[n]:
			// Your own containers (AB_SERVICES) are disconnected, never
			// removed: network rm -f would remove them.
			for _, c := range strings.Fields(strings.Join(u.lines("podman", "network", "inspect", n,
				"--format", "{{range .Containers}}{{.Name}} {{end}}"), " ")) {
				if u.quiet("podman", "network", "disconnect", n, c) {
					u.say("disconnected %s from %s", c, n)
				}
			}
			if u.podman("network", "rm", n) {
				u.say("removed network %s", n)
			}
		case ours(n):
			u.say("kept network %s: agentbox does not know that it made it. If you do not need it, remove it: podman network rm %s", n, n)
		}
	}
	for _, v := range names(u.lines("podman", "volume", "ls", "--format", "{{.Name}}")) {
		switch {
		case slices.Contains(coreVolumes, v) || volumes[v]:
			if u.podman("volume", "rm", v) {
				u.say("removed volume %s", v)
			}
		case ours(v):
			u.say("kept volume %s: agentbox does not know that it made it. If you do not need it, remove it: podman volume rm %s", v, v)
		}
	}
}

// used gives the networks and the named volumes with a name of agentbox
// (ab-*) that the containers use. A volume or a network of yours with
// another name stays, also when a sidecar uses it.
func (u *Uninstall) used(containers []string) (networks, volumes map[string]bool) {
	networks, volumes = map[string]bool{}, map[string]bool{}
	if len(containers) == 0 {
		return
	}
	args := append([]string{"container", "inspect", "--format",
		`{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}|{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}`},
		containers...)
	for _, l := range u.lines("podman", args...) {
		nets, vols, _ := strings.Cut(l, "|")
		for _, n := range strings.Fields(nets) {
			networks[n] = ours(n)
		}
		for _, v := range strings.Fields(vols) {
			volumes[v] = ours(v)
		}
	}
	return
}

// rmi removes each image that is on this host. An image that a container
// of yours uses stays.
func (u *Uninstall) rmi(images []string) {
	for _, img := range images {
		if u.quiet("podman", "image", "exists", img) && u.quiet("podman", "rmi", img) {
			u.say("removed image %s", img)
		}
	}
}

// builtImages gives the images that agentbox built here for a Module, by
// their label. An image that you built from an image of agentbox has the
// label too. Thus only an image with the name prefix of agentbox counts.
func (u *Uninstall) builtImages() []string {
	var out []string
	for _, img := range names(u.lines("podman", "images", "--filter", "label=agentbox.build", "--format", "{{.Repository}}:{{.Tag}}")) {
		if strings.HasPrefix(img, "localhost/agentbox-") {
			out = append(out, img)
		}
	}
	return out
}

// removeImages removes the images that the first question names.
func (u *Uninstall) removeImages() {
	// Replaced images kept for a session that still ran on them: their
	// record goes with the cache.
	data, _ := os.ReadFile(filepath.Join(u.paths.cache(), "retired-images"))
	for _, l := range strings.Split(string(data), "\n") {
		if f := strings.Fields(l); len(f) == 2 && u.quiet("podman", "rmi", f[1]) {
			u.say("removed image %s (replaced earlier)", f[1])
		}
	}
	images := slices.Clone(coreImages)
	for _, img := range append(u.moduleNames(kindImages, u.errw), u.builtImages()...) {
		if !slices.Contains(images, img) {
			images = append(images, img)
		}
	}
	u.rmi(images)
}

// namePins names each image that stays because only an image pin of the
// user names it: the user can use it for other work, or have the only copy.
// The user already saw the list gitImages.
func (u *Uninstall) namePins(gitImages []string) {
	named := slices.Concat(coreImages, gitImages, u.moduleNames(kindImages, io.Discard))
	for _, img := range u.moduleNames(kindPins, io.Discard) {
		if !slices.Contains(named, img) && u.quiet("podman", "image", "exists", img) {
			u.say("kept image %s: a setting of yours names it. If you do not need it, remove it: podman rmi %s", img, img)
		}
	}
}

// gitImages gives the images of the Modules from git that are on this
// host. The first question does not remove them. Thus the list has no
// image of agentbox, no image that agentbox built here, and no image that
// a shared Module or a Module of yours names too.
func (u *Uninstall) gitImages() []string {
	images := u.moduleNames(kindGitImages, u.errw)
	if len(images) == 0 {
		return nil
	}
	main := slices.Concat(coreImages, u.builtImages(), u.moduleNames(kindImages, io.Discard))
	var out []string
	for _, img := range images {
		if !slices.Contains(main, img) && u.quiet("podman", "image", "exists", img) {
			out = append(out, img)
		}
	}
	return out
}

// removeSecrets removes the Secrets of agentbox and of the Modules, and
// lists the Secrets that stay.
func (u *Uninstall) removeSecrets() {
	known := slices.Clone(coreSecrets)
	for _, s := range u.moduleNames(kindSecrets, u.errw) {
		if !slices.Contains(known, s) {
			known = append(known, s)
		}
	}
	for _, s := range known {
		if u.quiet("podman", "secret", "inspect", s) && u.podman("secret", "rm", s) {
			u.say("removed secret %s", s)
		}
	}
	if _, err := exec.LookPath("podman"); err != nil {
		return
	}
	out, err := u.kids.Output(u.kids.Command("podman", "secret", "ls", "--format", "{{.Name}}"))
	if err != nil {
		u.note("podman cannot list the secrets that stay; list them with: podman secret ls")
		return
	}
	var stay []string
	for _, s := range names(strings.Split(string(out), "\n")) {
		if !slices.Contains(known, s) {
			stay = append(stay, s)
		}
	}
	if len(stay) == 0 {
		return
	}
	u.say("kept these Podman secrets, because agentbox knows no module that uses them. Remove those that you do not need: podman secret rm <name>")
	for _, s := range stay {
		u.say("  %s", manifest.ShownText(s))
	}
}

// --- The files -------------------------------------------------------------------

// removeFiles removes the cache, the files of the installation and, with
// filesToo, your files. It stops at the first error. When the cache, the
// install directory or the directory of your files is a link, it removes
// nothing in the target of the link, and says what stays.
func (u *Uninstall) removeFiles(secretsToo, filesToo bool) error {
	cache := u.paths.cache()
	modules := cache + "/modules"
	if info, err := os.Stat(modules); secretsToo || err != nil || !info.IsDir() {
		target, err := release.RemoveTop(cache)
		if err != nil {
			return err
		}
		if target != "" {
			u.sayRemoved(cache, target)
		}
	} else if target, ok := release.LinkTarget(cache); ok {
		u.say("kept the link %s; the files in %s stay: they have the names of the secrets that agentbox made, for agentbox uninstall --all", cache, target)
	} else {
		// The index of the Modules has the for_each names that agentbox
		// made: a later agentbox uninstall --all needs them.
		entries, err := os.ReadDir(cache)
		if err != nil {
			return err
		}
		for _, e := range entries {
			if e.Name() == "modules" || e.Name() == "modules.lock" {
				continue
			}
			if err := release.RemoveAll(cache + "/" + e.Name()); err != nil {
				return err
			}
		}
		u.say("kept %s: the names of the secrets that agentbox made, for agentbox uninstall --all", modules)
	}
	for _, s := range stamps {
		if err := os.Remove(u.paths.CacheHome + "/" + s); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if removed, err := u.env.RemoveGitGuard(); err != nil {
		return err
	} else if removed {
		u.say("removed git-guard; git is the system's again")
	}
	if kept, err := u.env.RemoveEnvironment(); err != nil {
		return err
	} else if kept != "" {
		u.say("kept %s: not as agentbox wrote it; remove it yourself if it is only for agentbox", kept)
	}
	if err := u.env.RemoveLinks(); err != nil {
		return err
	}
	if removed, target, err := u.env.RemoveInstalled(); err != nil {
		return err
	} else if removed {
		u.sayRemoved(u.env.InstallDir, target)
	}
	home := u.paths.Home
	if filesToo {
		target, err := release.RemoveTop(home)
		if err != nil {
			return err
		}
		u.sayRemoved(home, target)
		return nil
	}
	u.say("kept %s; remove it with: rm -rf '%s'", home, home)
	if !secretsToo {
		u.say("kept the Podman secrets; list them with: podman secret ls")
	}
	return nil
}

// sayRemoved tells that path is gone. target is not empty when path was a
// link: then only the link is gone.
func (u *Uninstall) sayRemoved(path, target string) {
	if target != "" {
		u.say("removed the link %s; the files in %s stay", path, target)
		return
	}
	u.say("removed %s", path)
}
