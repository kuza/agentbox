package manifest

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"net/netip"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// This file has the parts of format 2 that need no values: the checks of
// Load, and the declarations that resolve.format2 fills. The README of
// tests/manifest-2 describes the keys and the codes.

// format2 is what a Manifest of format 2 declares, after the checks.
type format2 struct {
	values     []valueDecl
	pins       map[string]string // the name of an image -> the full name of its Setting
	builds     []Build
	networks   []Network
	sidecars   []sidecarDecl
	warnings   []warningDecl
	hostAccess []accessDecl
	hook       *hookDecl
	// coreSecret is the local name of the Secret of the host program. Only
	// the core uses it. Empty: no host program.
	coreSecret string
}

// condition is the key when. A nil condition is always true.
type condition struct {
	setting string // the full name
	scheme  string // the scheme of the URL, or "" for the test set
	set     bool
}

type valueDecl struct {
	name string
	// url is the full name of the Setting with the URL, and trim the
	// suffixes to remove from its path.
	url  string
	trim []trimStep
	// Or: text when the condition is true, else otherwise.
	text, otherwise string
	when            *condition
}

type trimStep struct {
	suffix string
	repeat bool
}

type warningDecl struct {
	text string
	when *condition
}

type sidecarDecl struct {
	Sidecar          // the parts with no Settings
	path    string   // sidecars.0
	args    int      // the number of arguments
	env     []string // the names of the variables
	secrets []string // the names of the variables with a Secret
	files   []fileDecl
}

type fileDecl struct {
	Mount
	template []segment // a file template; nil for another kind
	when     *condition
	at       string // sidecars.0.files.1
}

// segment is a part of a file template: a text that stays as it is, or a
// for_each block.
type segment struct {
	text string
	list string // the full name of the list Setting of a block, else ""
}

type accessDecl struct {
	DeclaredAccess
	private bool
	at      string // host_access.0
}

type hookDecl struct {
	image    Image // a zero Image: the agentbox image
	program  string
	code     []byte
	steps    []HookStep
	files    []string // names of Host access items
	slots    []Slot
	takeAway bool
}

// The core images that a Manifest can name. agentbox pins them. Only a
// Sidecar uses nginx, and only a Hook uses agentbox.
const (
	coreNginx    = "nginx"
	coreAgentbox = "agentbox"
)

// maxFiles is the highest number of items in files of all Sidecars of a
// Module. The shared Modules need 2 at most.
const maxFiles = 100

// moduleNetworks are the networks of agentbox that a Sidecar can use.
var moduleNetworks = []string{"ab-internal", "ab-egress"}

// The names localhost/agentbox-* that agentbox itself uses.
var coreBuilds = []string{"localhost/agentbox-squid"}

const refName = `(?:[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]+)?/)?[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*)*`

var (
	imageRefRE = regexp.MustCompile(`^` + refName + `(?::[A-Za-z0-9_][A-Za-z0-9._-]{0,127})?(?:@sha256:[0-9a-f]{64})?$`)
	// digestRefRE is name@sha256:<digest> with no tag.
	digestRefRE = regexp.MustCompile(`^(` + refName + `)@sha256:[0-9a-f]{64}$`)
	mountPathRE = regexp.MustCompile(`^/[A-Za-z0-9._/-]+$`)
	copyNameRE  = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9._-]*$`)
	itemNameRE  = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]*$`)
)

// registryName is true when the image name has the name of a registry: the
// first part has a "." or a port. These hosts are not a registry: localhost
// and a loopback address.
func registryName(name string) bool {
	host, _, ok := strings.Cut(strings.ToLower(name), "/")
	if !ok || !strings.ContainsAny(host, ".:") {
		return false
	}
	host, _, _ = strings.Cut(host, ":")
	last := host[strings.LastIndexByte(host, '.')+1:]
	if last == "localhost" || last == "localdomain" {
		return false
	}
	// A host with a number at its end is an IPv4 address, also in a short
	// form such as 127.1. Only the full form is good.
	if _, err := strconv.ParseUint(last, 0, 64); err == nil || strings.Trim(last, "0123456789") == "" {
		ip, err := netip.ParseAddr(host)
		return err == nil && !ip.IsLoopback() && !ip.IsUnspecified()
	}
	return true
}

// pinnedRef is true for the only form of an image with git rules:
// <registry>/<name>@sha256:<digest>.
func pinnedRef(ref string) bool {
	p := digestRefRE.FindStringSubmatch(ref)
	return p != nil && registryName(p[1])
}

// lineOf gives the line of path, or of its nearest table or list. The
// reader gives no line for a table in an array on one line.
// In format 1, such a key has no line.
func (m *Module) lineOf(path string) int {
	if m.format < 2 {
		return m.l[path]
	}
	for p := path; p != ""; {
		if n := m.l[p]; n > 0 {
			return n
		}
		if n := m.l[p+".#"]; n > 0 {
			return n
		}
		i := strings.LastIndexByte(p, '.')
		if i < 0 {
			break
		}
		p = p[:i]
	}
	return 0
}

// fault adds a Broken problem of format 2 at path, and returns errStop. The
// text gets the path.
func (m *Module) fault(code, path, format string, args ...any) error {
	m.broken(code, path, m.lineOf(path), path+": "+fmt.Sprintf(format, args...))
	return errStop
}

func (m *Module) count(path string) int {
	n, _ := strconv.Atoi(m.v[path+".#"])
	return n
}

func (m *Module) strings(path string) []string {
	var out []string
	for i := range m.count(path) {
		out = append(out, m.v[path+"."+strconv.Itoa(i)])
	}
	return out
}

// settingChecks checks the keys regex, range and not_empty of the Setting
// s, and that only a single value has a command.
func (m *Module) settingChecks(s string) error {
	p := "settings." + s
	if m.has(p + ".regex") {
		re := m.v[p+".regex"]
		_, err := regexp.Compile(re)
		if err == nil {
			_, err = regexp.Compile(`\A(?:` + re + `)\z`)
		}
		if err != nil || re == "" {
			return m.fault("bad-regex", p+".regex", "'%s' is not a regular expression of Go (RE2)", re)
		}
	}
	if m.has(p + ".range") {
		lim := words(m.v[p+".range"])
		ok := len(lim) == 2
		if ok {
			lo, _ := strconv.ParseInt(lim[0], 10, 64)
			hi, _ := strconv.ParseInt(lim[1], 10, 64)
			ok = lo <= hi
		}
		if !ok {
			return m.fault("bad-range", p+".range", "give two numbers, the lowest first: [1024, 65535]")
		}
	}
	isList := m.v[p+".list"] == "1"
	if m.v[p+".not_empty"] == "1" && !isList {
		return m.fault("bad-setting", p+".not_empty", "only a setting with list = true can have not_empty")
	}
	if m.v[p+".check"] == "command" && isList {
		return m.fault("bad-setting", p+".check", "a list setting cannot have the check command")
	}
	return nil
}

// secretMaker checks the keys generate, base64 and hook of the Secret k. A
// Secret has at most one of them.
func (m *Module) secretMaker(k string) error {
	p := "secrets." + k
	n := 0
	for _, key := range []string{"generate", "hook"} {
		if m.v[p+"."+key] == "1" {
			n++
		}
	}
	if m.has(p + ".base64") {
		n++
		if _, ok := base64Text(m.v[p+".base64"], ""); !ok {
			return m.fault("bad-secret", p+".base64", "the pattern needs {value} one time, and no other substitution: write {{ and }} for { and }")
		}
	}
	if n > 1 {
		return m.fault("bad-secret", p, "use only one of generate, base64 and hook")
	}
	if m.v[p+".generate"] == "1" && m.has(p+".for_each") {
		return m.fault("bad-secret", p, "a secret with for_each cannot have generate")
	}
	return nil
}

// checkFormat2 checks the keys of format 2 with no values, and fills m.f2.
func (m *Module) checkFormat2() error {
	m.f2 = &format2{pins: map[string]string{}}
	if m.hasCode {
		return m.fault("code-in-format-2", "format", "a module of format 2 has no mcp.sh: use a [hook], and remove mcp.sh")
	}
	for _, f := range []func() error{m.checkImages, m.checkBuilds, m.checkValues, m.checkNetworks,
		m.checkHostAccess, m.checkHook, m.checkSidecars, m.checkWarnings, m.checkTexts} {
		if err := f(); err != nil {
			return err
		}
	}
	return nil
}

// checkImages checks [images] and [image_pins].
func (m *Module) checkImages() error {
	for _, img := range m.images {
		p := "images." + img.Name
		switch {
		case img.Name == coreNginx || img.Name == coreAgentbox:
			return m.fault("reserved-image", p, "'%s' is the name of an image of agentbox: use another name", img.Name)
		case m.gitRule && !pinnedRef(img.Ref):
			return m.fault("image-not-pinned", p, "with git rules, an image must be <registry>/<name>@sha256:<digest>, with no tag")
		case !imageRefRE.MatchString(img.Ref):
			return m.fault("bad-image", p, "'%s' is not the name of an image", img.Ref)
		}
	}
	for _, name := range words(m.v["image_pins"]) {
		p := "image_pins." + name
		s := m.v[p]
		at := "settings." + s
		if !m.has("images." + name) {
			return m.fault("bad-image-pin", p, "[images] has no '%s'", name)
		}
		if m.full[s] == "" {
			return m.fault("bad-image-pin", p, "'%s' is not a setting of the manifest", s)
		}
		// The image of the Manifest is the default, and the form of an
		// image is the Check.
		for _, key := range []string{"default", "check", "regex", "range", "list", "required", "lowercase"} {
			// "0" is false for the last three keys, and a value for the
			// other ones.
			no := key == "list" || key == "required" || key == "lowercase"
			if v := m.v[at+"."+key]; v != "" && (v != "0" || !no) {
				return m.fault("bad-image-pin", p, "the setting %s of an image pin can have only a help, not %s", s, key)
			}
		}
		m.f2.pins[name] = m.full[s]
	}
	return nil
}

// ownName is true when name is <prefix><module> or <prefix><module>-<more>.
func (m *Module) ownName(prefix, name string) bool {
	rest, ok := strings.CutPrefix(name, prefix+m.name)
	return ok && nameRE.MatchString(strings.TrimPrefix(name, prefix)) && (rest == "" || len(rest) > 1 && rest[0] == '-')
}

// moduleFile gives the bytes of the file name of the Module that the key at
// path names. help is a text for a file that is missing.
func (m *Module) moduleFile(path, name, help string) ([]byte, error) {
	if !fs.ValidPath(name) || name == "." {
		return nil, m.fault("bad-path", path, "'%s' is not a path in the directory of the module: use a relative path with no . and no ..", name)
	}
	data, ok := m.raw[name]
	if !ok {
		if help != "" {
			help = ": " + messageText(help)
		}
		return nil, m.fault("missing-file", path, "the module has no file '%s'%s", name, help)
	}
	return data, nil
}

// checkBuilds checks [builds], and computes the fingerprints.
func (m *Module) checkBuilds() error {
	dir := filepath.Dir(m.file)
	for _, name := range words(m.v["builds"]) {
		p := "builds." + name
		image, file, context := m.v[p+".image"], m.v[p+".containerfile"], m.v[p+".context"]
		switch {
		case m.gitRule:
			return m.fault("local-build", p, "with git rules, a module cannot build an image on this host")
		case name == coreNginx || name == coreAgentbox:
			return m.fault("reserved-image", p, "'%s' is the name of an image of agentbox: use another name", name)
		case m.has("images." + name):
			return m.fault("duplicate-image", p, "'%s' is also in [images]", name)
		case !m.ownName("localhost/agentbox-", image) || slices.Contains(coreBuilds, image):
			return m.fault("bad-image", p+".image", "'%s' must be localhost/agentbox-%s, or that name with -<more>", image, m.name)
		case slices.ContainsFunc(m.f2.builds, func(b Build) bool { return b.Image == image }):
			return m.fault("duplicate-image", p+".image", "another build makes '%s'", image)
		}
		help := m.v[p+".help"]
		data, err := m.moduleFile(p+".containerfile", file, help)
		if err != nil {
			return err
		}
		if !fs.ValidPath(context) || context == "." {
			return m.fault("bad-path", p+".context", "'%s' is not a directory in the directory of the module", context)
		}
		found := false
		for f := range m.raw {
			found = found || strings.HasPrefix(f, context+"/")
		}
		if !found {
			return m.fault("missing-file", p+".context", "the module has no files in the directory '%s'", context)
		}
		var inputs strings.Builder
		for _, in := range words(m.v[p+".inputs"]) {
			b, err := m.moduleFile(p+".inputs", in, help)
			if err != nil {
				return err
			}
			inputs.Write(b)
		}
		m.f2.builds = append(m.f2.builds, Build{
			Name: name, Image: image,
			Containerfile: filepath.Join(dir, file), Context: filepath.Join(dir, context),
			Fingerprint: fingerprint(data, inputs.String()),
		})
	}
	return nil
}

// fingerprint is image_fingerprint of lib/images.sh with one build argument:
// the joined inputs, with no newline at their end. Thus the label
// agentbox.build of an image that bash built stays valid.
func fingerprint(containerfile []byte, inputs string) string {
	h := sha256.New()
	h.Write(containerfile)
	h.Write([]byte(strings.TrimRight(inputs, "\n") + "\n"))
	return hex.EncodeToString(h.Sum(nil))[:16]
}

// condition reads the key when of the table at path.
func (m *Module) condition(path string) (*condition, error) {
	p := path + ".when"
	if !m.has(p + ".setting") {
		return nil, nil
	}
	s := m.v[p+".setting"]
	c := &condition{setting: m.full[s], scheme: m.v[p+".scheme"], set: m.v[p+".set"] == "1"}
	switch {
	case c.setting == "":
		return nil, m.fault("bad-condition", p, "'%s' is not a setting of the manifest", s)
	case m.has(p+".scheme") == m.has(p+".set"):
		return nil, m.fault("bad-condition", p, "give one of scheme and set")
	case m.has(p + ".set"):
		return c, nil
	case !m.isURL(s):
		return nil, m.fault("bad-condition", p, "scheme needs a setting with the check url or url-base and no list")
	case c.scheme != "http" && c.scheme != "https":
		return nil, m.fault("bad-condition", p, "the scheme must be http or https")
	}
	return c, nil
}

// isURL is true when the Setting with the short name s holds one URL.
func (m *Module) isURL(s string) bool {
	return checkFields[m.v["settings."+s+".check"]] != nil && !m.list[m.full[s]]
}

// checkValues checks [values].
func (m *Module) checkValues() error {
	for _, name := range words(m.v["values"]) {
		p := "values." + name
		d := valueDecl{name: name, text: m.v[p+".text"], otherwise: m.v[p+".else"]}
		if name == "item" || name == "index" || name == "module" || name == "value" {
			return m.fault("bad-value-table", p, "'%s' is a reserved name: use another name", name)
		}
		var err error
		if d.when, err = m.condition(p); err != nil {
			return err
		}
		isURL, isText := m.has(p+".url") || m.has(p+".trim_suffix.#"), m.has(p+".text") || m.has(p+".else") || d.when != nil
		switch {
		case isURL && !isText && m.has(p+".url") && m.count(p+".trim_suffix") > 0:
			s := m.v[p+".url"]
			if !m.isURL(s) {
				return m.fault("bad-value-table", p+".url", "'%s' is not a setting with the check url or url-base and no list", s)
			}
			d.url = m.full[s]
			for i := range m.count(p + ".trim_suffix") {
				q := fmt.Sprintf("%s.trim_suffix.%d", p, i)
				t := trimStep{suffix: m.v[q+".suffix"], repeat: m.v[q+".repeat"] == "1"}
				// The suffix is one or more parts of a path. Thus a host
				// name and a part of a name always stay.
				if !strings.HasPrefix(t.suffix, "/") {
					return m.fault("bad-value-table", q+".suffix", "'%s' must start with /", t.suffix)
				}
				// The path of base has no / at its end.
				if t.suffix != "/" && strings.HasSuffix(t.suffix, "/") {
					return m.fault("bad-value-table", q+".suffix", "'%s' cannot end with /: use one more step with the suffix /", t.suffix)
				}
				d.trim = append(d.trim, t)
			}
		case isText && !isURL && m.has(p+".text") && m.has(p+".else") && d.when != nil:
			for _, key := range []string{"text", "else"} {
				if strings.ContainsAny(m.v[p+"."+key], "| ") {
					return m.fault("bad-value-table", p+"."+key, "the text cannot have a | or a space")
				}
			}
		default:
			return m.fault("bad-value-table", p, "give url and trim_suffix, or text, else and when")
		}
		m.f2.values = append(m.f2.values, d)
	}
	return nil
}

// checkNetworks checks [[networks]].
func (m *Module) checkNetworks() error {
	for i := range m.count("networks") {
		p := fmt.Sprintf("networks.%d", i)
		name := m.declText(m.v[p+".name"])
		switch {
		case !m.ownName("ab-mcp-", name):
			return m.fault("bad-network", p+".name", "'%s' must be ab-mcp-%s, or that name with -<more>", name, m.name)
		case m.v[p+".internal"] != "1":
			return m.fault("bad-network", p+".internal", "a network of a module must have internal = true")
		case slices.Contains(m.f2.networks, Network{Name: name, Internal: true}):
			return m.fault("duplicate-network", p+".name", "the network '%s' is in the manifest two times", name)
		}
		m.f2.networks = append(m.f2.networks, Network{Name: name, Internal: true})
	}
	return nil
}

// checkHostAccess checks [[host_access]].
func (m *Module) checkHostAccess() error {
	for i := range m.count("host_access") {
		p := fmt.Sprintf("host_access.%d", i)
		s := m.v[p+".setting"]
		d := accessDecl{at: p, private: m.v[p+".private"] == "1", DeclaredAccess: DeclaredAccess{
			Name: m.v[p+".name"], Setting: m.full[s], Path: m.v[p+".file"], Args: m.strings(p + ".args"),
			Port: m.full[m.v[p+".port"]], Optional: m.v[p+".optional"] == "1", Help: m.v[p+".help"],
		}}
		if !itemNameRE.MatchString(d.Name) {
			return m.fault("bad-host-access", p+".name", "'%s' is not a name: use a-z, 0-9, _ and -", d.Name)
		}
		if slices.ContainsFunc(m.f2.hostAccess, func(o accessDecl) bool { return o.Name == d.Name }) {
			return m.fault("bad-host-access", p+".name", "another item has the name '%s'", d.Name)
		}
		if m.has(p+".setting") && d.Setting == "" {
			return m.fault("bad-host-access", p+".setting", "'%s' is not a setting of the manifest", s)
		}
		var err error
		switch m.v[p+".kind"] {
		case "file":
			d.Kind = AccessFile
			err = m.checkHostFile(d, s)
		case "program":
			d.Kind = AccessProgram
			err = m.checkHostProgram(d, s)
		default:
			err = m.fault("unknown-kind", p+".kind", "'%s' is not a kind of host access that this agentbox knows: use file or program", m.v[p+".kind"])
		}
		if err != nil {
			return err
		}
		m.f2.hostAccess = append(m.f2.hostAccess, d)
		m.declared.HostAccess = append(m.declared.HostAccess, d.DeclaredAccess)
	}
	return nil
}

func (m *Module) checkHostFile(d accessDecl, s string) error {
	switch {
	case m.has(d.at+".args.#") || m.has(d.at+".port"):
		return m.fault("bad-host-access", d.at, "args and port are for the kind program")
	case m.has(d.at+".setting") == m.has(d.at+".file"):
		return m.fault("bad-host-access", d.at, "a host file needs one of setting and file")
	case d.Setting != "" && (m.v["settings."+s+".check"] != "file" || m.list[d.Setting]):
		return m.fault("bad-host-access", d.at+".setting", "the setting %s needs the check file and no list", s)
	case d.Setting != "" && d.Optional && m.v["settings."+s+".default"] != "":
		// The Check of the default fails when the host has no such file.
		return m.fault("bad-host-access", d.at+".setting", "the setting %s of an optional host file cannot have a default", s)
	case d.Setting == "":
		rel := strings.TrimPrefix(d.Path, "/")
		if !fs.ValidPath(rel) || rel == "." || strings.HasPrefix(rel, "~") {
			return m.fault("bad-path", d.at+".file", "'%s' must be an absolute path, or a path in the agentbox home, with no ~, . and ..", d.Path)
		}
	}
	return nil
}

func (m *Module) checkHostProgram(d accessDecl, s string) error {
	port := m.v[d.at+".port"]
	switch {
	case m.has(d.at+".file") || d.private || d.Optional:
		return m.fault("bad-host-access", d.at, "file, private and optional are for the kind file")
	case d.Setting == "" || m.v["settings."+s+".check"] != "command":
		return m.fault("bad-host-access", d.at, "a host program needs a setting with the check command")
	case d.Port == "" || m.v["settings."+port+".check"] != "port" || m.list[d.Port]:
		return m.fault("bad-host-access", d.at, "a host program needs a port: a setting with the check port and no list")
	case m.callerSecret == "":
		return m.fault("bad-host-access", d.at, "a host program needs a server with caller = true: the proxy of agentbox checks the caller token")
	case m.f2.coreSecret != "":
		return m.fault("bad-host-access", d.at, "a module can have only one host program")
	}
	for _, k := range words(m.v["secrets"]) {
		if k == "bridge_key" {
			return m.fault("reserved-secret", m.secretAt(k), "agentbox makes bridge_key for a host program; remove it")
		}
	}
	// The core makes this Secret and gives it only to its own proxy.
	m.f2.coreSecret = "bridge_key"
	m.secret["bridge_key"] = m.spre + "bridge_key"
	m.ownSecrets = append(m.ownSecrets, m.spre+"bridge_key")
	m.declared.OwnSecrets = m.ownSecrets
	return nil
}

// checkHook checks [hook] and the Secrets with hook = true.
func (m *Module) checkHook() error {
	secretHook := ""
	for _, k := range words(m.v["secrets"]) {
		if m.v["secrets."+k+".hook"] == "1" && secretHook == "" {
			secretHook = k
		}
	}
	if !m.has("hook.image") {
		if secretHook != "" {
			return m.fault("bad-hook", m.secretAt(secretHook), "secrets.%s has hook = true, but the manifest has no [hook]", secretHook)
		}
		return nil
	}
	h := &hookDecl{program: m.v["hook.program"], files: words(m.v["hook.files"]), takeAway: m.v["hook.take_away_on_failure"] == "1"}
	// The Hook runs in the image of the Manifest: an image pin does not
	// apply (checkImages gives [images], not the pins).
	name := m.v["hook.image"]
	switch {
	case m.has("images." + name):
		h.image = Image{Name: name, Ref: m.v["images."+name]}
	case name != coreAgentbox:
		return m.fault("bad-hook", "hook.image", "'%s' is not agentbox, and not a name in [images]", name)
	case m.gitRule:
		return m.fault("image-not-pinned", "hook.image", "with git rules, a hook runs only in an image of [images]")
	}
	var err error
	if h.code, err = m.moduleFile("hook.program", h.program, ""); err != nil {
		return err
	}
	for _, s := range words(m.v["hook.steps"]) {
		step := HookStep(s)
		if step != StepCheck && step != StepStart && step != StepSecretValue {
			return m.fault("bad-hook", "hook.steps", "'%s' is not a step: use check, start and secret_value", s)
		}
		if slices.Contains(h.steps, step) {
			return m.fault("bad-hook", "hook.steps", "'%s' is there two times", s)
		}
		h.steps = append(h.steps, step)
	}
	if len(h.steps) == 0 {
		return m.fault("bad-hook", "hook.steps", "a hook needs one step or more")
	}
	if slices.Contains(h.steps, StepSecretValue) != (secretHook != "") {
		return m.fault("bad-hook", "hook.steps", "the step secret_value and a secret with hook = true need each other")
	}
	for i, f := range h.files {
		if !slices.ContainsFunc(m.f2.hostAccess, func(d accessDecl) bool { return d.Name == f && d.Kind == AccessFile }) {
			return m.fault("bad-hook", "hook.files", "'%s' is not a host file of [[host_access]]", f)
		}
		if slices.Contains(h.files[:i], f) {
			return m.fault("bad-hook", "hook.files", "'%s' is there two times", f)
		}
	}
	start := slices.Contains(h.steps, StepStart)
	for i := range m.count("hook.slots") {
		p := fmt.Sprintf("hook.slots.%d", i)
		s := Slot{Name: m.v[p+".name"], Secret: m.v[p+".secret"] == "1"}
		if !itemNameRE.MatchString(s.Name) {
			return m.fault("bad-hook", p+".name", "'%s' is not a name: use a-z, 0-9, _ and -", s.Name)
		}
		if slices.ContainsFunc(h.slots, func(o Slot) bool { return o.Name == s.Name }) {
			return m.fault("bad-hook", p+".name", "another slot has the name '%s'", s.Name)
		}
		h.slots = append(h.slots, s)
	}
	if !start && (len(h.slots) > 0 || h.takeAway) {
		return m.fault("bad-hook", "hook.steps", "slots and take_away_on_failure need the step start")
	}
	m.f2.hook = h
	return nil
}

// checkSidecars checks [[sidecars]].
func (m *Module) checkSidecars() error {
	taken, files := map[string]bool{}, 0
	if m.f2.coreSecret != "" {
		// The proxy and the forwarder of the host program.
		taken["ab-mcp-"+m.name], taken["ab-mcp-"+m.name+"-relay"] = true, true
	}
	for i := range m.count("sidecars") {
		p := fmt.Sprintf("sidecars.%d", i)
		d := sidecarDecl{path: p, args: m.count(p + ".args"), env: words(m.v[p+".env"]), secrets: words(m.v[p+".secret_env"])}
		d.Name = m.declText(m.v[p+".name"])
		if !m.ownName("ab-mcp-", d.Name) {
			return m.fault("bad-sidecar", p+".name", "'%s' must be ab-mcp-%s, or that name with -<more>", d.Name, m.name)
		}
		if taken[d.Name] {
			return m.fault("duplicate-sidecar", p+".name", "the module makes the sidecar '%s' already", d.Name)
		}
		if err := m.sidecarImage(p, &d); err != nil {
			return err
		}
		if err := m.sidecarNetworks(p, &d); err != nil {
			return err
		}
		if err := m.sidecarSecrets(p, &d); err != nil {
			return err
		}
		if files += m.count(p + ".files"); files > maxFiles {
			return m.fault("too-many-files", p+".files", "the sidecars of a module can have %d files at most", maxFiles)
		}
		if err := m.sidecarFiles(p, &d); err != nil {
			return err
		}
		if m.has(p + ".upstream") {
			d.Upstream = m.declText(m.v[p+".upstream"])
			// An earlier Sidecar: runtime starts them in this order.
			if !slices.ContainsFunc(m.f2.sidecars, func(o sidecarDecl) bool { return o.Name == d.Upstream }) {
				return m.fault("bad-upstream", p+".upstream", "'%s' is not a sidecar before this one", d.Upstream)
			}
		}
		for _, part := range []string{"env", "secret_env", "secret_files", "files"} {
			if m.has(p+"."+part) || m.has(p+"."+part+".#") {
				d.Parts = append(d.Parts, part)
			}
		}
		slices.SortFunc(d.Parts, func(a, b string) int { return m.partAt(p, a) - m.partAt(p, b) })
		taken[d.Name] = true
		m.f2.sidecars = append(m.f2.sidecars, d)
	}
	return nil
}

// partAt gives the place of a part of a Sidecar in the file.
func (m *Module) partAt(path, part string) int {
	if n, ok := m.nth[path+"."+part]; ok {
		return n
	}
	return m.nth[path+"."+part+".#"]
}

func (m *Module) sidecarImage(p string, d *sidecarDecl) error {
	name := m.v[p+".image"]
	b := slices.IndexFunc(m.f2.builds, func(b Build) bool { return b.Name == name })
	switch {
	case m.has("images." + name):
		// The View sets the reference: a Setting can pin the image.
		d.Image = SidecarImage{Kind: ImageRegistry, Name: name}
	case b >= 0:
		d.Image = SidecarImage{Kind: ImageBuild, Name: name, Ref: m.f2.builds[b].Image}
	case name == coreNginx:
		d.Image = SidecarImage{Kind: ImageCore, Name: name}
	default:
		return m.fault("unknown-image", p+".image", "'%s' is not nginx, and not a name in [images] or [builds]", name)
	}
	return nil
}

func (m *Module) sidecarNetworks(p string, d *sidecarDecl) error {
	for _, t := range words(m.v[p+".networks"]) {
		n := m.declText(t)
		if !slices.Contains(moduleNetworks, n) && !slices.Contains(m.f2.networks, Network{Name: n, Internal: true}) {
			return m.fault("unknown-network", p+".networks", "'%s' is not ab-internal, ab-egress or a network of [[networks]]", n)
		}
		if slices.Contains(d.Networks, n) {
			return m.fault("duplicate-network", p+".networks", "'%s' is there two times", n)
		}
		d.Networks = append(d.Networks, n)
	}
	if len(d.Networks) == 0 {
		// Podman would give the container its default network, with a way out.
		return m.fault("unknown-network", p+".networks", "a sidecar needs one network or more")
	}
	d.DNS = words(m.v[p+".dns"])
	for _, a := range d.DNS {
		if ip, err := netip.ParseAddr(a); err != nil || ip.Zone() != "" {
			return m.fault("bad-dns", p+".dns", "'%s' is not an IP address", a)
		}
	}
	return nil
}

// secretEach gives the full name of the list Setting of the Secret k, or
// "" for a Secret with no for_each. ok is false when a Sidecar cannot use
// a Secret with this name.
func (m *Module) secretEach(k string) (list string, ok bool) {
	if fe, each := m.v["secrets."+k+".for_each"]; each {
		return m.full[fe], true
	}
	return "", m.secret[k] != "" && k != m.f2.coreSecret
}

func (m *Module) sidecarSecrets(p string, d *sidecarDecl) error {
	for _, env := range d.secrets {
		at := p + ".secret_env." + env
		k := m.v[at]
		list, ok := m.secretEach(k)
		if !ok {
			return m.fault("unknown-secret", at, "'%s' is not a secret that this sidecar can get", k)
		}
		if (list != "") != strings.Contains(env, "{index}") {
			return m.fault("bad-substitution", at, "a secret with for_each needs {index} in the name of the variable, and only such a secret can have it")
		}
		for _, other := range append(slices.Clone(d.env), d.secrets...) {
			if other != env && indexed(env, other) || other == env && slices.Contains(d.env, env) {
				return m.fault("duplicate-env", at, "the variable '%s' is there two times", other)
			}
		}
	}
	for _, k := range words(m.v[p+".secret_files"]) {
		at := p + ".secret_files." + k
		if list, ok := m.secretEach(k); !ok || list != "" {
			return m.fault("unknown-secret", at, "'%s' is not a secret that this sidecar can get as a file", k)
		}
		f := SecretFile{Secret: m.secret[k], Path: m.v[at]}
		if err := m.mountPath(at, f.Path, d); err != nil {
			return err
		}
		d.SecretFiles = append(d.SecretFiles, f)
	}
	return nil
}

// indexed is true when a number for {index} in the template gives name, or
// when name is a template too and the two can give one name: one prefix
// starts with the other one, and one suffix ends with the other one.
func indexed(template, name string) bool {
	pre, post, ok := strings.Cut(template, "{index}")
	if !ok {
		return false
	}
	if pre2, post2, ok := strings.Cut(name, "{index}"); ok {
		return (strings.HasPrefix(pre, pre2) || strings.HasPrefix(pre2, pre)) &&
			(strings.HasSuffix(post, post2) || strings.HasSuffix(post2, post))
	}
	mid, ok1 := strings.CutPrefix(name, pre)
	mid, ok2 := strings.CutSuffix(mid, post)
	return ok1 && ok2 && mid != "" && strings.Trim(mid, "0123456789") == ""
}

// mountPath checks a path in the container of d.
func (m *Module) mountPath(at, p string, d *sidecarDecl) error {
	if !mountPathRE.MatchString(p) || path.Clean(p) != p {
		return m.fault("bad-path", at, "'%s' is not an absolute path in the sidecar with only letters, digits, . _ - and /", p)
	}
	if slices.ContainsFunc(d.files, func(f fileDecl) bool { return f.Path == p }) ||
		slices.ContainsFunc(d.SecretFiles, func(f SecretFile) bool { return f.Path == p }) {
		return m.fault("duplicate-path", at, "the sidecar has '%s' two times", p)
	}
	return nil
}

func (m *Module) sidecarFiles(p string, d *sidecarDecl) error {
	for i := range m.count(p + ".files") {
		at := fmt.Sprintf("%s.files.%d", p, i)
		f := fileDecl{at: at}
		f.Path = m.v[at+".path"]
		if err := m.mountPath(at+".path", f.Path, d); err != nil {
			return err
		}
		var kinds []string
		for _, k := range []string{"file", "template", "host_file", "slot"} {
			if m.has(at + "." + k) {
				kinds = append(kinds, k)
			}
		}
		if len(kinds) != 1 {
			return m.fault("bad-file", at, "give one of file, template, host_file and slot")
		}
		name := m.v[at+"."+kinds[0]]
		f.Copy = path.Base(f.Path)
		switch kinds[0] {
		case "file", "template":
			data, err := m.moduleFile(at+"."+kinds[0], name, "")
			if err != nil {
				return err
			}
			if _, ok := m.texts[name]; !ok {
				m.texts[name] = string(data)
			}
			f.Kind, f.Content = MountFile, m.texts[name]
			if kinds[0] == "file" {
				f.Copy = path.Base(name)
			} else if f.template, err = m.parseTemplate(name, f.Content); err != nil {
				return err
			}
		case "host_file":
			f.Kind, f.From = MountHostFile, name
			if !slices.ContainsFunc(m.f2.hostAccess, func(a accessDecl) bool { return a.Name == name && a.Kind == AccessFile }) {
				return m.fault("bad-file", at, "'%s' is not a host file of [[host_access]]", name)
			}
		case "slot":
			f.Kind, f.From = MountSlot, name
			if m.f2.hook == nil || !slices.ContainsFunc(m.f2.hook.slots, func(s Slot) bool { return s.Name == name }) {
				return m.fault("bad-file", at, "'%s' is not a slot of the hook", name)
			}
		}
		// runtime writes each copy into the directory of the Sidecar.
		if !copyNameRE.MatchString(f.Copy) {
			return m.fault("bad-file", at, "the file name '%s' can have only letters, digits, . _ and -, with no . at the start", f.Copy)
		}
		if slices.ContainsFunc(d.files, func(o fileDecl) bool { return o.Copy == f.Copy }) {
			return m.fault("bad-file", at, "two files of this sidecar have the name '%s'", f.Copy)
		}
		var err error
		if f.when, err = m.condition(at); err != nil {
			return err
		}
		d.files = append(d.files, f)
	}
	return nil
}

// The marks of a for_each block in a file template. A mark is alone on its
// line, and does not go into the result.
var (
	blockStartRE = regexp.MustCompile(`^\s*# --- for_each ([A-Z][A-Z0-9_]*) ---\s*$`)
	blockEndRE   = regexp.MustCompile(`^\s*# --- end for_each ---\s*$`)
	blockMarkRE  = regexp.MustCompile(`^\s*# --- (end )?for_each\b`)
)

// parseTemplate splits the file template name into its segments.
func (m *Module) parseTemplate(name, data string) ([]segment, error) {
	bad := func(line int, format string, args ...any) error {
		file := filepath.Join(filepath.Dir(m.file), name)
		m.problems = append(m.problems, Problem{
			Code: "bad-template", File: file, Line: line, Kind: Broken, Effect: Keep,
			Text: fmt.Sprintf("%s:%d: %s (bad-template)", file, line, fmt.Sprintf(format, args...)),
		})
		return errStop
	}
	if segs, ok := m.segments[name]; ok {
		return segs, nil
	}
	segs := []segment{{}}
	open := 0         // the line of the open block, or 0
	start, at := 0, 0 // the offsets of the segment and of the line in data
	for i, line := range strings.SplitAfter(data, "\n") {
		next := at + len(line)
		if mark := blockStartRE.FindStringSubmatch(line); mark != nil {
			fk := m.full[mark[1]]
			switch {
			case open > 0:
				return nil, bad(i+1, "a for_each block in the block of line %d", open)
			case !m.list[fk]:
				return nil, bad(i+1, "'%s' is not a setting with list = true", mark[1])
			case !m.checked(mark[1]):
				return nil, bad(i+1, "the setting %s has no check", mark[1])
			}
			open = i + 1
			segs[len(segs)-1].text = data[start:at]
			segs, start = append(segs, segment{list: fk}), next
		} else if blockEndRE.MatchString(line) {
			if open == 0 {
				return nil, bad(i+1, "an end for_each with no block")
			}
			open = 0
			segs[len(segs)-1].text = data[start:at]
			segs, start = append(segs, segment{}), next
		} else if blockMarkRE.MatchString(line) {
			return nil, bad(i+1, "a mark must be '# --- for_each <SETTING> ---' or '# --- end for_each ---'")
		} else if open == 0 && (strings.Contains(line, "{item}") || strings.Contains(line, "{index}")) {
			return nil, bad(i+1, "{item} and {index} need a for_each block")
		}
		at = next
	}
	if open > 0 {
		return nil, bad(open, "the for_each block has no '# --- end for_each ---'")
	}
	segs[len(segs)-1].text = data[start:]
	m.segments[name] = segs
	return segs, nil
}

// checkWarnings checks [[warnings]].
func (m *Module) checkWarnings() error {
	for i := range m.count("warnings") {
		p := fmt.Sprintf("warnings.%d", i)
		w := warningDecl{text: m.v[p+".text"]}
		if w.text == "" {
			return m.fault("bad-warning", p+".text", "the text is empty")
		}
		var err error
		if w.when, err = m.condition(p); err != nil {
			return err
		}
		m.f2.warnings = append(m.f2.warnings, w)
	}
	return nil
}

// checkTexts checks the substitutions of the texts of format 2, with no
// values yet.
func (m *Module) checkTexts() error {
	r := m.newResolve(nil, Where{})
	err := func() error {
		for _, p := range m.f2.texts() {
			if _, err := r.subst(p, m.v[p], "", false); err != nil {
				return err
			}
		}
		return nil
	}()
	m.problems = append(m.problems, r.probs...)
	return err
}

// texts gives the paths of the texts with substitutions.
func (f *format2) texts() []string {
	var out []string
	for _, d := range f.values {
		if d.when != nil {
			out = append(out, "values."+d.name+".text", "values."+d.name+".else")
		}
	}
	for i := range f.warnings {
		out = append(out, fmt.Sprintf("warnings.%d.text", i))
	}
	for _, d := range f.sidecars {
		for _, e := range d.env {
			out = append(out, d.path+".env."+e)
		}
		for i := range d.args {
			out = append(out, fmt.Sprintf("%s.args.%d", d.path, i))
		}
	}
	return out
}
