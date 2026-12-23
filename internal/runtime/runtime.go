// Package runtime makes Podman match the Plan of a Module: its networks,
// its images, its Secrets and its Sidecars. It is the Go form of
// start_sidecar and its helpers (lib/sidecars.sh, lib/images.sh). The
// names, the labels, the order of the arguments and the config hash are the
// same. Thus an update from a Script module to a Plan does not make a
// Sidecar again when nothing changed.
//
// The owner rule: each container, network and image that Apply makes has the
// label agentbox.module with the owner key of its Module. A name with the
// label of another Module is refused, when that Module is in AB_MCP. The
// label of a Module that is not in AB_MCP does not count: Apply makes the
// item again. An item with no label is from an agentbox before the label.
// Apply uses such a network or image as it is, and takes over the name of
// such a container.
package runtime

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/manifest"
)

const ownerLabel = "agentbox.module"

// Runtime has what Apply needs from the start.
type Runtime struct {
	Kids *children.Children
	// Stderr gets the output of podman and the messages.
	Stderr io.Writer
	// Cache is the cache directory of agentbox, <XDG_CACHE_HOME>/agentbox.
	Cache string
	// Nginx is the reference of the core image nginx.
	Nginx string
	// Restart makes each Sidecar again (AB_RESTART, AB_UPGRADE).
	Restart bool
	// Listed are the owner keys of the Modules in AB_MCP.
	Listed []string
}

// Failure tells why Apply did not start the Module. With TakeAway, the
// caller removes what the Module runs. With Keep, it stays for the open
// sessions. Text has no value of a Secret.
type Failure struct {
	Effect manifest.Effect
	Text   string
}

func (f *Failure) Error() string { return f.Text }

func keep(format string, a ...any) error {
	return &Failure{Effect: manifest.Keep, Text: fmt.Sprintf(format, a...)}
}

func takeAway(format string, a ...any) error {
	return &Failure{Effect: manifest.TakeAway, Text: fmt.Sprintf(format, a...)}
}

// apply is one run of Apply.
type apply struct {
	*Runtime
	plan *manifest.Plan
	ids  map[string]string // the IDs of the Podman secrets
}

// Apply makes Podman match p. It stops at the first failure: the Sidecars
// that it started before stay. nil: all Sidecars of p run.
func (r *Runtime) Apply(p *manifest.Plan) *Failure {
	a := &apply{Runtime: r, plan: p}
	for _, step := range []func() error{a.supported, a.secrets, a.networks, a.builds, a.sidecars} {
		if err := step(); err != nil {
			var f *Failure
			if !errors.As(err, &f) {
				f = &Failure{Effect: manifest.Keep, Text: err.Error()}
			}
			return f
		}
	}
	return nil
}

// supported refuses the parts of a Plan that Apply does not make yet.
func (a *apply) supported() error {
	if len(a.plan.HostAccess) > 0 {
		return keep("this agentbox cannot give host access to a module yet")
	}
	for _, s := range a.plan.Sidecars {
		for _, m := range s.Mounts {
			if m.Kind != manifest.MountFile {
				return keep("this agentbox cannot mount %s in %s yet", m.Path, s.Name)
			}
		}
	}
	return nil
}

// --- podman ------------------------------------------------------------------

// podman runs podman and gives its stdout. When it fails, the error has the
// reason from its stderr. show: its stderr goes to the terminal too, as it
// comes (an image pull shows its progress).
func (r *Runtime) podman(show bool, args ...string) (string, error) {
	cmd := r.Kids.Command("podman", args...)
	return r.run(cmd, show)
}

func (r *Runtime) run(cmd *exec.Cmd, show bool) (string, error) {
	var out, errs bytes.Buffer
	if cmd.Stdout == nil {
		cmd.Stdout = &out
	}
	var w io.Writer = &errs
	if show {
		w = io.MultiWriter(&errs, r.Stderr)
	}
	cmd.Stderr = w
	err := r.Kids.Run(cmd)
	// podman ended with status 0, and a process that stays holds its stderr.
	if errors.Is(err, exec.ErrWaitDelay) {
		err = nil
	}
	if err != nil {
		if why := reason(errs.String()); why != "" {
			err = &podmanError{why, err}
		}
	}
	return strings.TrimRight(out.String(), "\n"), err
}

// podmanError is the reason that podman gave, with the exit status in err.
type podmanError struct {
	why string
	err error
}

func (e *podmanError) Error() string { return e.why }
func (e *podmanError) Unwrap() error { return e.err }

// reason gives the first "Error: " line of the stderr of podman, else its
// last line that is not empty.
func reason(stderr string) string {
	last := ""
	for l := range strings.Lines(stderr) {
		l = strings.TrimSpace(l)
		if why, ok := strings.CutPrefix(l, "Error: "); ok {
			return why
		}
		if l != "" {
			last = l
		}
	}
	return last
}

// exists runs "podman <kind> exists <name>": status 1 is no.
func (r *Runtime) exists(kind, name string) (bool, error) {
	_, err := r.podman(false, kind, "exists", name)
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 1 {
		return false, nil
	}
	return err == nil, err
}

// refused applies the owner rule to a name (owner_refuses,
// lib/sidecars.sh). owner is the owner key in the mark of the name, or "".
func (a *apply) refused(name, owner string) error {
	if owner == "" || owner == a.plan.Owner || !slices.Contains(a.Listed, owner) {
		return nil
	}
	if git, ok := strings.CutPrefix(owner, "git:"); ok {
		return keep("%s belongs to MCP module '%s' (from git): remove '%s' from AB_MCP or rename its source file", name, git, git)
	}
	return keep("%s belongs to MCP module '%s': use another name", name, owner)
}

func (a *apply) label() string { return ownerLabel + "=" + a.plan.Owner }

// --- Secrets -----------------------------------------------------------------

// secrets reads the IDs of the Podman secrets. It makes the Secrets that
// agentbox generates, one time. A missing Secret of the user takes the
// Module away.
func (a *apply) secrets() error {
	if err := a.readSecrets(); err != nil {
		return err
	}
	own := slices.Clone(a.plan.Generate)
	if a.plan.CallerSecret != "" {
		own = append(own, a.plan.CallerSecret)
	}
	var missing []string
	need := func(name string) {
		if _, ok := a.ids[name]; !ok && !slices.Contains(own, name) && !slices.Contains(missing, name) {
			missing = append(missing, name)
		}
	}
	for _, s := range a.plan.Sidecars {
		for _, e := range s.SecretEnv {
			need(e.Secret)
		}
		for _, f := range s.SecretFiles {
			need(f.Secret)
		}
	}
	if len(missing) > 0 {
		return takeAway("missing podman secrets %s (agentbox setup, or README, Setup in detail, step 5)", strings.Join(missing, " "))
	}
	for _, name := range own {
		if err := a.makeSecret(name); err != nil {
			return err
		}
	}
	return nil
}

func (a *apply) readSecrets() error {
	out, err := a.podman(true, "secret", "ls", "--format", "{{.Name}} {{.ID}}")
	if err != nil {
		return keep("cannot list the Podman secrets (podman secret ls failed)")
	}
	a.ids = map[string]string{}
	for l := range strings.Lines(out) {
		if name, id, _ := strings.Cut(strings.TrimSpace(l), " "); name != "" {
			a.ids[name] = id
		}
	}
	return nil
}

// makeSecret makes the Secret name with a random value, if it does not
// exist. podman gets the value on its stdin, never as an argument.
func (a *apply) makeSecret(name string) error {
	if _, ok := a.ids[name]; ok {
		return nil
	}
	value := make([]byte, 32)
	rand.Read(value) // never fails
	text := strings.NewReplacer("/", "", "+", "", "=", "").Replace(base64.StdEncoding.EncodeToString(value))
	cmd := a.Kids.Command("podman", "secret", "create", name, "-")
	cmd.Stdin = strings.NewReader(text)
	id, err := a.run(cmd, false)
	if err != nil {
		// Another start can have made it since the list.
		if lerr := a.readSecrets(); lerr != nil {
			return lerr
		}
		if _, ok := a.ids[name]; ok {
			return nil
		}
		return keep("could not create the Podman secret %s: %v", name, err)
	}
	a.ids[name] = id
	fmt.Fprintf(a.Stderr, "agentbox: created secret %s\n", name)
	return nil
}

// --- networks ----------------------------------------------------------------

func (a *apply) networks() error {
	for _, n := range a.plan.Networks {
		if err := a.network(n.Name); err != nil {
			return err
		}
	}
	return nil
}

// network makes the network name with --internal, or checks the one that is
// there.
func (a *apply) network(name string) error {
	there, err := a.exists("network", name)
	if err != nil {
		return keep("cannot look for the network %s: %v", name, err)
	}
	if !there {
		err := a.createNetwork(name)
		if err == nil {
			return nil
		}
		// Another start can have made it since: then check that one.
		if there, _ = a.exists("network", name); !there {
			return err
		}
	}
	internal, owner, err := a.inspectNetwork(name)
	if err != nil {
		return keep("cannot inspect the network %s: %v", name, err)
	}
	if err := a.refused(name, owner); err != nil {
		return err
	}
	if owner != "" && owner != a.plan.Owner {
		return a.replaceNetwork(name, owner)
	}
	if !internal {
		return takeAway("podman network %s is not --internal: its containers would have a way out. Remove it, and the next start makes it again: podman network rm %s", name, name)
	}
	return nil
}

// replaceNetwork removes the network name of a Module that is not in
// AB_MCP, and makes it for this Module. Another start can do the same now.
// Thus after a failure, it accepts a network that has the mark already.
func (a *apply) replaceNetwork(name, owner string) error {
	mine := func() bool {
		internal, owner, err := a.inspectNetwork(name)
		return err == nil && internal && owner == a.plan.Owner
	}
	// No -f: it would remove the containers that use the network.
	if _, err := a.podman(false, "network", "rm", name); err != nil {
		if mine() {
			return nil
		}
		// Gone: the other start did not make it again yet.
		if there, eerr := a.exists("network", name); there || eerr != nil {
			return keep("%s belongs to MCP module '%s', which is not in AB_MCP, and agentbox cannot remove it yet: %v", name, owner, err)
		}
	}
	err := a.createNetwork(name)
	if err != nil && mine() {
		return nil
	}
	return err
}

// inspectNetwork gives whether the network is --internal, and its owner key.
func (a *apply) inspectNetwork(name string) (internal bool, owner string, err error) {
	out, err := a.podman(false, "network", "inspect", name, "--format", `{{.Internal}}|{{index .Labels "`+ownerLabel+`"}}`)
	in, owner, _ := strings.Cut(out, "|")
	return in == "true", owner, err
}

func (a *apply) createNetwork(name string) error {
	if _, err := a.podman(false, "network", "create", "--internal", "--label", a.label(), name); err != nil {
		return keep("could not create the network %s: %v", name, err)
	}
	return nil
}

// --- images ------------------------------------------------------------------

// builds builds each image that is missing or that comes from other files
// (image_ensure, lib/images.sh).
func (a *apply) builds() error {
	for _, b := range a.plan.Builds {
		there, err := a.exists("image", b.Image)
		if err != nil {
			return keep("cannot look for the image %s: %v", b.Image, err)
		}
		if there {
			owner := a.imageField(b.Image, `{{index .Labels "`+ownerLabel+`"}}`)
			if err := a.refused(b.Image, owner); err != nil {
				return err
			}
			current, err := a.podman(false, "images", "-q", "--filter", "reference="+b.Image, "--filter", "label=agentbox.build="+b.Fingerprint)
			if err != nil {
				return keep("cannot inspect the image %s: %v", b.Image, err)
			}
			if current != "" && (owner == "" || owner == a.plan.Owner) {
				continue
			}
			fmt.Fprintf(a.Stderr, "agentbox: %s was built from another Containerfile or build settings; rebuilding...\n", b.Image)
			if err := a.retire(b.Image); err != nil {
				return keep("%v", err)
			}
		}
		if err := a.build(b); err != nil {
			return err
		}
	}
	return nil
}

// imageField gives a field of an image, or "" when podman cannot give it.
func (a *apply) imageField(image, format string) string {
	out, _ := a.podman(false, "image", "inspect", "-f", format, image)
	return out
}

// retire records the ID of image for images_cleanup (lib/images.sh), which
// removes the replaced image.
func (a *apply) retire(image string) error {
	id := a.imageField(image, "{{.Id}}")
	if id == "" {
		return nil
	}
	if err := os.MkdirAll(a.Cache, 0o777); err != nil {
		return err
	}
	f, err := os.OpenFile(a.Cache+"/retired-images", os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintf(f, "%s %s\n", image, id)
	return errors.Join(err, f.Close())
}

var digitsRE = regexp.MustCompile(`^[0-9]+$`)

// build builds an image, with the labels of build_local (lib/images.sh) and
// the mark of the owner. The label agentbox.pulled keeps the date of the
// base image.
func (a *apply) build(b manifest.Build) error {
	pulled := a.imageField(b.Image, `{{index .Labels "agentbox.pulled"}}`)
	if !digitsRE.MatchString(pulled) {
		pulled = a.imageField(b.Image, "{{.Created.Unix}}")
	}
	args := []string{"build", "--layers=false", "--label", "agentbox.build=" + b.Fingerprint, "--label", a.label()}
	if digitsRE.MatchString(pulled) {
		args = append(args, "--label", "agentbox.pulled="+pulled)
	}
	fmt.Fprintf(a.Stderr, "agentbox: building %s...\n", b.Image)
	cmd := a.Kids.Command("podman", append(args, "-t", b.Image, "-f", b.Containerfile, b.Context)...)
	// The steps of the build go to the terminal.
	cmd.Stdout = a.Stderr
	if _, err := a.run(cmd, true); err != nil {
		return keep("could not build %s: %v", b.Image, err)
	}
	return nil
}

// --- Sidecars ----------------------------------------------------------------

func (a *apply) sidecars() error {
	for _, s := range a.plan.Sidecars {
		if err := a.sidecar(s); err != nil {
			return err
		}
	}
	return nil
}

// sidecar starts the container of s, if the one that runs is not current.
func (a *apply) sidecar(s manifest.Sidecar) error {
	args, err := a.runArgs(s)
	if err != nil {
		return err
	}
	// One podman call for the owner and for current. An error: no container.
	state, _ := a.podman(false, "inspect", "-f",
		`{{.State.Running}}|{{index .Config.Labels "agentbox.config"}}|{{.ImageName}}|{{.Image}}|{{index .Config.Labels "`+ownerLabel+`"}}`, s.Name)
	fields := strings.Split(state, "|")
	if len(fields) != 5 {
		fields = make([]string, 5)
	}
	if err := a.refused(s.Name, a.owner(s.Name, fields[4])); err != nil {
		return err
	}
	hash := configHash(append(slices.Clone(args), a.secretIDs(args)))
	if !a.Restart && a.current(hash, fields) {
		return nil
	}
	// A container that runs goes only when podman has the new image: a wrong
	// image pin must not stop the server of the open sessions.
	if fields[0] == "true" {
		image := args[len(args)-len(s.Args)-1]
		there, err := a.exists("image", image)
		if err == nil && !there {
			_, err = a.podman(true, "pull", image)
		}
		if err != nil {
			return keep("could not get the image %s for %s: %v", image, s.Name, err)
		}
	}
	// -v: with the anonymous volumes of the container. When it fails, podman
	// run --replace gives the reason.
	a.podman(false, "rm", "-f", "-v", s.Name)
	if _, err := a.podman(true, append([]string{"run", "-d", "--replace", "--name", s.Name, "--label", "agentbox.config=" + hash}, args...)...); err != nil {
		return keep("could not start %s: %v", s.Name, err)
	}
	return nil
}

// runArgs gives the arguments of podman run that the config hash covers. It
// writes the copies of the files.
func (a *apply) runArgs(s manifest.Sidecar) ([]string, error) {
	args := []string{"--label", a.label()}
	add := func(v ...string) { args = append(args, v...) }
	for _, n := range s.Networks {
		add("--network", n)
	}
	for _, d := range s.DNS {
		add("--dns", d)
	}
	if s.Upstream != "" {
		// nginx resolves the name of its upstream one time, when it starts.
		// The ID in a label makes it again together with the upstream.
		id, _ := a.podman(false, "inspect", "-f", "{{.Id}}", s.Upstream)
		add("--label", "agentbox.upstream="+id)
	}
	for _, part := range s.Parts {
		switch part {
		case "env":
			for _, e := range s.Env {
				add("-e", e.Name+"="+e.Value)
			}
		case "secret_env":
			for _, e := range s.SecretEnv {
				add("--secret", e.Secret+",type=env,target="+e.Name)
			}
		case "secret_files":
			for _, f := range s.SecretFiles {
				opt := f.Secret
				if f.Path != "/run/secrets/"+f.Secret {
					opt += ",target=" + f.Path
				}
				add("--secret", opt)
			}
		case "files":
			if len(s.Mounts) == 0 {
				continue
			}
			dir, err := a.copies(s)
			if err != nil {
				return nil, err
			}
			for _, m := range s.Mounts {
				add("-v", dir+"/"+m.Copy+":"+m.Path+":ro,Z")
			}
		}
	}
	switch s.Image.Kind {
	case manifest.ImageCore:
		add(a.Nginx)
	default:
		add(s.Image.Ref)
	}
	return append(args, s.Args...), nil
}

// current is true when the container runs, has the config hash, and runs the
// image that its tag names now (sidecar_current, lib/sidecars.sh).
func (a *apply) current(hash string, state []string) bool {
	running, label, tag, image := state[0], state[1], state[2], state[3]
	if running != "true" || label != hash || tag == "" {
		return false
	}
	id := a.imageField(tag, "{{.Id}}")
	return id != "" && id == image
}

// configHash is config_hash of lib/sidecars.sh: the arguments, and the
// content of each file that an argument names (a path, or the source of a
// "src:dst" mount).
func configHash(args []string) string {
	h := sha256.New()
	for _, arg := range args {
		io.WriteString(h, arg+"\n")
	}
	for _, arg := range args {
		src, _, _ := strings.Cut(arg, ":")
		if !strings.HasPrefix(src, "/") {
			continue
		}
		if info, err := os.Stat(src); err != nil || !info.Mode().IsRegular() {
			continue
		}
		if data, err := os.ReadFile(src); err == nil {
			h.Write(data)
		}
	}
	return hex.EncodeToString(h.Sum(nil))[:16]
}

// secretIDs gives the lines "secret <name> <ID>" of the Secrets in args
// (secret_ids, lib/sidecars.sh). A Secret that was made again has a new ID.
func (a *apply) secretIDs(args []string) string {
	var lines []string
	for i, arg := range args {
		if i > 0 && args[i-1] == "--secret" {
			name, _, _ := strings.Cut(arg, ",")
			lines = append(lines, "secret "+name+" "+a.ids[name])
		}
	}
	return strings.Join(lines, "\n")
}

// --- the copies of the files -------------------------------------------------

// dir joins the text as bash does, and does not clean the path: the path of
// a copy is a part of the config hash, and a cleaned "<link>/.." is another
// directory. The same applies to each path below the cache.
func (a *apply) dir(container string) string { return a.Cache + "/sidecars/" + container }

// copyOwner gives the owner key in the file .module of the copies.
func (a *apply) copyOwner(container string) string {
	data, _ := os.ReadFile(a.dir(container) + "/.module")
	return strings.TrimRight(string(data), "\n")
}

// owner gives the owner key of a container: its label, or, with no label,
// the owner of its copies.
func (a *apply) owner(container, label string) string {
	if label != "" {
		return label
	}
	return a.copyOwner(container)
}

// copies writes the files of s to the cache and gives their directory
// (sidecar_dir and cache_write, lib/sidecars.sh). A container mounts a copy,
// never a file of the Module. The owner rule applies before the first write.
func (a *apply) copies(s manifest.Sidecar) (string, error) {
	dir := a.dir(s.Name)
	mine := a.copyOwner(s.Name) == a.plan.Owner
	if !mine {
		label, _ := a.podman(false, "inspect", "-f", `{{index .Config.Labels "`+ownerLabel+`"}}`, s.Name)
		if err := a.refused(s.Name, a.owner(s.Name, label)); err != nil {
			return "", err
		}
	}
	if err := os.MkdirAll(dir, 0o777); err != nil {
		return "", keep("cannot write in %s: %v", dir, err)
	}
	if !mine {
		if err := a.write(dir, ".module", strings.NewReader(a.plan.Owner+"\n")); err != nil {
			return "", err
		}
	}
	for _, m := range s.Mounts {
		if err := a.write(dir, m.Copy, strings.NewReader(m.Content)); err != nil {
			return "", err
		}
	}
	return dir, nil
}

// write writes a file with mode 644 and renames it into place: a container
// that runs keeps the file that it mounted.
func (a *apply) write(dir, name string, content io.Reader) error {
	f, err := os.CreateTemp(dir, name+".*")
	if err != nil {
		return keep("cannot write in %s: %v", dir, err)
	}
	a.Kids.CleanOnSignal(f.Name())
	defer a.Kids.NoCleanOnSignal(f.Name())
	_, err = io.Copy(f, content)
	err = errors.Join(err, f.Chmod(0o644), f.Close())
	if err == nil {
		err = os.Rename(f.Name(), dir+"/"+name)
	}
	if err != nil {
		os.Remove(f.Name())
		return keep("cannot write %s/%s: %v", dir, name, err)
	}
	return nil
}
