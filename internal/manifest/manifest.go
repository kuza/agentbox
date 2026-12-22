// Package manifest reads the Manifest of a Module (module.toml) and gives
// its views. mcp_load (lib/mcp.sh) reads its records (Module.Records).
// Before ticket 18, a bash loader in lib/mcp.sh had the same rules
// (git show bfdb76e:lib/mcp.sh).
//
//   - Load reads a Module one time: the Manifest, the checks that need no
//     Setting values, the declared view, and the git tree id of the whole
//     directory.
//   - Engine.View applies the Settings: defaults, lowercase, lists, the
//     built-in Checks, for_each and the substitutions. It never runs code
//     of the Module.
//   - Engine.Plan is View, then the rules of Host access and the Hook. It
//     gives a Plan or a Refusal (plan.go).
//
// The golden cases of tests/manifest show the results. Their runner gives
// each case to mcp_load and to this package (tests/run.sh,
// test_manifest_conformance). The design note of the package is
// .scratch/go-core/manifest-interface.md.
//
// Format 1 is read as a part of format 2. A Manifest of format 2 has the
// keys of format 1 except own_secrets, and the keys of format2.go. Only a
// shared Module can have format 2 now.
package manifest

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/toml"
)

// Origin is the place of a Module.
type Origin int

const (
	// Shared is a Module of agentbox (mcp/<name>/).
	Shared Origin = iota
	// Local is a Module of yours (mcp.local/<name>/).
	Local
	// Git is a Module from git (a version directory in mcp.git.d/).
	Git
)

// Source names the Module that Load reads.
type Source struct {
	Name   string
	Origin Origin
	// Dir is the directory of the Module on disk, for the messages. For a
	// Module from git, it is the version directory that the link names.
	// The caller resolves it one time.
	Dir string
	// SchemaDir is the directory of the schemas (lib/toml-schema).
	SchemaDir string
}

// ProblemKind tells which part of a Module has a problem.
type ProblemKind int

const (
	// Broken is a fault of the Manifest (status 2 of mcp_load).
	Broken ProblemKind = iota
	// Setting is a missing value or a value that fails its Check
	// (status 1 of mcp_load).
	Setting
	// Consent: the code of the Module has no Consent proof for its tree
	// (Module.Allowed).
	Consent
	// Access is a host file that is missing, or an item of Host access that
	// the rules refuse.
	Access
	// Hook is a refusal by the Hook, with its reason.
	Hook
	// HookFailure is a Hook that did not give a valid answer.
	HookFailure
)

// Effect tells what a problem does to the Module at a start.
type Effect int

const (
	// Keep: the Module stays out of this start, and what it runs stays.
	Keep Effect = iota
	// TakeAway: the Module stays out of the start, and agentbox removes
	// what it runs.
	TakeAway
)

// Problem is one problem of a Module. A problem is data, not a Go error.
type Problem struct {
	// Code is the code of the golden cases: bad-value, missing-setting,
	// url, duplicate-server, ...
	Code string
	// Key is the full name of the Setting for a Setting problem, and the
	// path of the key in the Manifest (servers.0.url) for a Broken
	// problem. For an Access problem, it is the name of the item, and for a
	// Hook or a HookFailure problem, the step. It is empty for a problem of
	// the whole Module, such as a link.
	Key string
	// File and Line give the place of a Broken problem: module.toml and
	// the line of the key, or the path of a bad entry such as a link.
	// Line 0: no line.
	File string
	Line int
	Kind ProblemKind
	// Effect: Keep for Broken, TakeAway for Setting, Consent, Access and
	// Hook. For HookFailure: Keep, or TakeAway for the step start of a Hook
	// with take_away_on_failure = true.
	Effect Effect
	// Text is the message, as mcp_load gives it in MCP_PROBLEM.
	Text string
}

// Module is a Module that Load read. It does not change after Load, and is
// safe for concurrent use.
type Module struct {
	name    string
	origin  Origin
	file    string // the path of module.toml for the messages
	tree    string
	sha     string
	format  int
	hasCode bool
	gitRule bool

	// v and l are the values and the lines of the TOML reader, by the
	// flat path (servers.0.name), as toml_load gives them to bash.
	v map[string]string
	l map[string]int
	// nth is the place of each path in the records: the order of the file.
	nth map[string]int

	pre      string            // the prefix of the full names of the Settings
	spre     string            // the prefix of the Podman names of the Secrets
	full     map[string]string // the full name of each Setting, by its short name
	settings []string          // the full names, in the order of the Manifest
	short    map[string]string // the short name of each full name (git rules only)
	required map[string]bool
	list     map[string]bool
	help     map[string]string // the help of each Setting, by its full name

	description  string
	secret       map[string]string // the Podman name of each local name
	secrets      []string          // the Podman names of the Secrets with no for_each
	secretHelp   map[string]string // by the Podman name
	ownSecrets   []string
	callerSecret string
	images       []Image
	servers      int
	f2           *format2          // the parts of format 2, else nil
	raw          map[string][]byte // the files of the Module, during Load only
	// texts and segments have each mounted file one time, during Load only.
	texts    map[string]string
	segments map[string][]segment

	declared Declared
	problems []Problem
}

// Image is an image of the Manifest: its local name and its reference.
type Image struct {
	Name string
	Ref  string
}

// Declared is what the Manifest declares, with no values of Settings: the
// consent screen and the update screen show it ("The declared view" in
// tests/manifest/README).
type Declared struct {
	Servers      []DeclaredServer
	Egress       []DeclaredEgress
	Secrets      []string // the Podman names; a Secret with for_each is a template
	OwnSecrets   []string
	CallerSecret string
	Images       []Image
	// HostAccess are the items of Host access, with no values.
	HostAccess []DeclaredAccess
	// Code is true when the Module has an mcp.sh.
	Code bool
}

// DeclaredAccess is one item of Host access as the Manifest declares it.
type DeclaredAccess struct {
	Name string // the name of the item, unique in the Manifest
	Kind AccessKind
	// Setting is the full name of the Setting with the path (File) or the
	// command (Program). It is empty for a path that the Manifest gives.
	Setting string
	// Path is the path that the Manifest gives (File). A relative path is
	// relative to the agentbox home.
	Path     string
	Args     []string // the words after the command (Program)
	Port     string   // the full name of the Setting with the port (Program)
	Optional bool
	Help     string
}

// DeclaredServer is a server as a template. {module}, {{ and }} become
// their text. {item} and the Settings stay as the Manifest writes them.
type DeclaredServer struct {
	Name    string // the full name
	URL     string
	Caller  bool
	ForEach string // the full name of the for_each Setting
}

// DeclaredEgress is an egress host, after the substitutions {module}, {{
// and }}.
type DeclaredEgress struct {
	Host string
	// From has the full names of the Settings of a host from a Setting,
	// each one time.
	From []string
	// Warnings: domain, ip, port.
	Warnings []string
}

// Name gives the name of the Module.
func (m *Module) Name() string { return m.name }

// OwnerKey gives the key of the owner mark: "git:<name>" for a Module from
// git, else the name (mcp_owner_key).
func (m *Module) OwnerKey() string {
	if m.origin == Git {
		return "git:" + m.name
	}
	return m.name
}

// Description gives the description of the Manifest, or "".
func (m *Module) Description() string { return m.description }

// Tree gives the git tree id of the files that Load read. It is empty when
// the directory has a link or another entry that is not a file or a
// directory.
func (m *Module) Tree() string { return m.tree }

// ManifestSHA gives the sha256 of module.toml, in hex, for module.index.
func (m *Module) ManifestSHA() string { return m.sha }

// IsScript is true for a Script module: format 1 with an mcp.sh.
func (m *Module) IsScript() bool { return m.format == 1 && m.hasCode }

// Problems gives the problems that Load found. Each one is Broken. Load
// stops at the first one, as mcp_load does.
func (m *Module) Problems() []Problem { return slices.Clone(m.problems) }

// Declared gives the declared view. It is complete only when Problems is
// empty.
func (m *Module) Declared() Declared {
	d := m.declared
	d.Servers = slices.Clone(d.Servers)
	d.Egress = slices.Clone(d.Egress)
	for i := range d.Egress {
		d.Egress[i].From = slices.Clone(d.Egress[i].From)
		d.Egress[i].Warnings = slices.Clone(d.Egress[i].Warnings)
	}
	d.Secrets = slices.Clone(d.Secrets)
	d.OwnSecrets = slices.Clone(d.OwnSecrets)
	d.Images = slices.Clone(d.Images)
	d.HostAccess = slices.Clone(d.HostAccess)
	for i := range d.HostAccess {
		d.HostAccess[i].Args = slices.Clone(d.HostAccess[i].Args)
	}
	return d
}

// GitRules is true when the git rules apply: for a Module from git, and
// for a Module of yours with rules = "git".
func (m *Module) GitRules() bool { return m.gitRule }

// SettingKeys gives the full names of the Settings, in the order of the
// Manifest (MCP_CONFIG). With git rules, a full name is the prefix of the
// Module and the short name.
func (m *Module) SettingKeys() []string { return slices.Clone(m.settings) }

// The name of a Module or a Server (AB_NAME_RE, lib/paths.sh).
var nameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)

// gitNameOK is true when name can be the name of a Module with git rules
// (mcp_git_name_ok).
func gitNameOK(name string) bool {
	return nameRE.MatchString(name) && !strings.Contains(name, "--") && !strings.HasSuffix(name, "-")
}

// GitPrefix gives the prefix of the full names of the Settings of the
// Module name with git rules (setting_git_prefix): jira-cloud gives
// GITMOD_JIRA_CLOUD__.
func GitPrefix(name string) string {
	return "GITMOD_" + strings.ReplaceAll(strings.ToUpper(name), "-", "_") + "__"
}

// The built-in Checks, each with the fields that it gives.
var checkFields = map[string][]string{
	"url":      {"scheme", "host", "port", "hostport", "base"},
	"url-base": {"scheme", "host", "port", "hostport", "base"},
	"port":     nil,
	"name":     nil,
	"file":     nil,
}

// checkNames gives the names of the Checks of the key check, for a message.
// The Check command is new in format 2.
func (m *Module) checkNames() []string {
	names := []string{"url", "url-base", "port", "name", "file"}
	if m.format >= 2 {
		names = append(names, "command")
	}
	return names
}

// checked is true when the Setting with the short name s has a Check of
// its characters. A substitution and a for_each need one.
func (m *Module) checked(s string) bool {
	return m.v["settings."+s+".check"] != "" || m.v["settings."+s+".regex"] != "" || m.v["settings."+s+".range"] != ""
}

// errStop ends the checks of Load or View at a Broken problem.
var errStop = errors.New("stop")

// Load reads the Module in fsys, the directory of the Module. It reads
// module.toml one time, as a part of the git tree id of the whole
// directory. The tree id has the rule of mcp_git_dir_tree
// (lib/mcp-git.sh). Then Load checks the Manifest with no values of
// Settings: steps 1 to 5 of "The error" in tests/manifest/README.
//
// A fault of the Manifest gives a Module with a Broken problem, not an
// error. The same rule applies to each Module, also a shared Module and a
// Module in mcp.local/. Thus these entries give a Broken problem too:
//
//   - a link or another special file (not-a-file);
//   - a file or a directory that agentbox cannot read (unreadable);
//   - a name that is not UTF-8 (bad-file-name).
//
// The error is for a fault of fsys or of the schema, and for a directory
// with no module.toml.
//
// Format 2 is only for a shared Module now.
func Load(fsys fs.FS, src Source) (*Module, error) { return loadSource(fsys, src, false) }

// loadSource is Load. With open, each Module can have format 2: the tests
// use it for the git rules of format 2.
// shortcut: production code always gives false, until format 2 opens for
// each Module (ticket 38).
func loadSource(fsys fs.FS, src Source, open bool) (*Module, error) {
	m := &Module{
		name:       src.Name,
		origin:     src.Origin,
		file:       filepath.Join(src.Dir, "module.toml"),
		full:       map[string]string{},
		short:      map[string]string{},
		required:   map[string]bool{},
		list:       map[string]bool{},
		help:       map[string]string{},
		secret:     map[string]string{},
		secretHelp: map[string]string{},
		v:          map[string]string{},
		l:          map[string]int{},
		nth:        map[string]int{},
	}
	t := &tree{fsys: fsys, files: map[string][]byte{}}
	id, err := t.id(".")
	var bad *badEntry
	switch {
	case errors.As(err, &bad):
		// File keeps the path as it is. The text has its shown form: a
		// name can hold a terminal control character.
		at := filepath.Join(src.Dir, bad.path)
		shown, _ := shownForm(at)
		m.problems = append(m.problems, Problem{
			Code: bad.code, File: at, Kind: Broken, Effect: Keep,
			Text: fmt.Sprintf("%s: %s (%s)", shown, bad.text, bad.code),
		})
		return m, nil
	case err != nil:
		return nil, err
	case t.files["module.toml"] == nil:
		return nil, fmt.Errorf("%s: no module.toml", src.Dir)
	}
	m.tree = id
	// The bytes of the tree id are the bytes of the Manifest.
	data := t.files["module.toml"]
	sum := sha256.Sum256(data)
	m.sha = hex.EncodeToString(sum[:])
	if info, err := fs.Lstat(fsys, "mcp.sh"); err == nil && info.Mode().IsRegular() {
		m.hasCode = true
	}
	m.declared.Code = m.hasCode
	if err := m.read(data, src.SchemaDir, open); err != nil {
		return nil, err
	}
	if len(m.problems) > 0 {
		return m, nil
	}
	m.raw, m.texts, m.segments = t.files, map[string]string{}, map[string][]segment{}
	err = m.check()
	m.raw, m.texts, m.segments = nil, nil, nil
	if err != nil && !errors.Is(err, errStop) {
		return nil, err
	}
	return m, nil
}

// read reads module.toml with the TOML reader into v and l. A file of
// format 2 is read again with the schema of format 2. open: as loadSource.
func (m *Module) read(data []byte, schemaDir string, open bool) error {
	recs, err := toml.ReadManifest(filepath.Join(schemaDir, "manifest.toml"), data)
	if err != nil {
		return err
	}
	if len(recs) > 0 && recs[0].Type == "error" && recs[0].Key == "newer-format" {
		two, err := toml.ReadManifest(filepath.Join(schemaDir, "manifest-2.toml"), data)
		if err != nil {
			return err
		}
		if len(two) > 0 && two[0].Type == "error" && two[0].Key == "newer-format" {
			recs = two
		} else {
			// Format 2.
			if m.origin != Shared && !open {
				m.broken("newer-format", "format", recs[0].Line,
					"format 2 for your Modules and Modules from git comes in a later agentbox release; run `agentbox update`")
				return nil
			}
			recs = two
		}
	}
	for i, r := range recs {
		if r.Type == "error" {
			m.broken(r.Key, "", r.Line, r.Text)
			return nil
		}
		m.v[r.Key] = r.Text
		m.l[r.Key] = r.Line
		m.nth[r.Key] = i
	}
	m.format, _ = strconv.Atoi(m.v["format"])
	if _, ok := m.v["own_secrets"]; ok && m.format >= 2 {
		m.broken("unknown-key", "own_secrets", m.l["own_secrets"],
			"unknown key 'own_secrets': format 2 has no own_secrets; use generate = true in the table of the secret")
	}
	return nil
}

// brokenProblem gives a Broken problem of the key at line of module.toml.
// The text gets the place and the code, as in MCP_PROBLEM.
func (m *Module) brokenProblem(code, key string, line int, text string) Problem {
	return Problem{
		Code: code, Key: key, File: m.file, Line: line, Kind: Broken, Effect: Keep,
		Text: fmt.Sprintf("%s: %s (%s)", m.placeOf(line), text, code),
	}
}

// broken adds a Broken problem of the key at line of module.toml.
func (m *Module) broken(code, key string, line int, text string) {
	m.problems = append(m.problems, m.brokenProblem(code, key, line, text))
}

// placeOf gives "<file>:<line>", or "<file>" for line 0.
func (m *Module) placeOf(line int) string {
	if line > 0 {
		return m.file + ":" + strconv.Itoa(line)
	}
	return m.file
}

// brokenAt adds a Broken problem at the line of the key path, and returns
// errStop.
func (m *Module) brokenAt(code, path, text string) error {
	m.broken(code, path, m.l[path], text)
	return errStop
}

// has is true when the reader gave the key path.
func (m *Module) has(path string) bool {
	_, ok := m.v[path]
	return ok
}

// words splits a value of the reader at spaces, as bash does with
// "read -ra" or a word split.
func words(s string) []string {
	return strings.FieldsFunc(s, func(r rune) bool { return r == ' ' || r == '\t' || r == '\n' })
}

// settingAt gives the path that has the line of the header of
// [settings.<name>].
func (m *Module) settingAt(name string) string {
	for _, key := range []string{"required", "default", "check", "lowercase", "list", "help", "regex", "range", "not_empty"} {
		p := "settings." + name + "." + key
		if _, ok := m.l[p]; ok {
			return p
		}
	}
	if first := words(m.v["settings"]); len(first) > 0 && first[0] == name {
		return "settings"
	}
	return "settings." + name
}

// secretAt gives the path that has the line of the header of
// [secrets.<name>].
func (m *Module) secretAt(name string) string {
	at := "secrets." + name + ".help"
	if _, ok := m.l[at]; ok {
		return at
	}
	at = "secrets." + name + ".for_each"
	if _, ok := m.l[at]; !ok {
		if first := words(m.v["secrets"]); len(first) > 0 && first[0] == name {
			at = "secrets"
		}
	}
	return at
}

// check runs steps 1 to 5 of "The error" (tests/manifest/README), and
// makes the declared view (mcp_load --declared).
func (m *Module) check() error {
	if format, _ := strconv.Atoi(m.v["format"]); format < 1 {
		return m.brokenAt("bad-format", "format",
			fmt.Sprintf("format: %s is not a format; the first format is 1", m.v["format"]))
	}
	if m.name == "git" {
		m.broken("reserved-name", "", 0, "the name 'git' is for the modules from git: give the module another name")
		return errStop
	}
	if m.has("rules") {
		if m.v["rules"] != "git" {
			return m.brokenAt("bad-rules", "rules",
				fmt.Sprintf("rules: '%s' is not known: the only value is \"git\"", m.v["rules"]))
		}
		if m.origin == Shared {
			return m.brokenAt("rules-in-shared", "rules", "rules: a shared module cannot have rules: remove the key")
		}
		m.gitRule = true
	}
	if m.origin == Git {
		m.gitRule = true
	}
	m.spre = m.name + "_"
	if m.gitRule {
		m.pre = GitPrefix(m.name)
		m.spre = "git_" + m.name + "_"
		if !gitNameOK(m.name) {
			m.broken("bad-module-name", "", 0, fmt.Sprintf("the name '%s' must have only a-z, 0-9 and single '-' characters,"+
				" with no '-' at the end: with git rules, give the module another name", m.name))
			return errStop
		}
	}
	m.description = m.v["description"]
	for _, s := range words(m.v["settings"]) {
		if m.gitRule {
			if err := m.shortOK(s); err != nil {
				return err
			}
		}
		k := m.pre + s
		if m.gitRule {
			m.short[k] = s
		}
		m.full[s] = k
		m.settings = append(m.settings, k)
		m.required[k] = m.v["settings."+s+".required"] == "1"
		m.list[k] = m.v["settings."+s+".list"] == "1"
		if h := m.v["settings."+s+".help"]; h != "" {
			m.help[k] = h
		}
		if c := m.v["settings."+s+".check"]; c != "" {
			if names := m.checkNames(); !slices.Contains(names, c) {
				last := len(names) - 1
				return m.brokenAt("unknown-check", "settings."+s+".check",
					fmt.Sprintf("settings.%s.check: '%s' is not a check: use %s or %s", s, c, strings.Join(names[:last], ", "), names[last]))
			}
		}
		if err := m.settingChecks(s); err != nil {
			return err
		}
	}
	for _, k := range words(m.v["secrets"]) {
		if k == "mcp_caller" {
			return m.brokenAt("reserved-secret", m.secretAt(k),
				"secrets.mcp_caller: agentbox makes this secret for a server with caller = true; remove it")
		}
		if err := m.secretMaker(k); err != nil {
			return err
		}
		if m.has("secrets." + k + ".for_each") {
			m.declared.Secrets = append(m.declared.Secrets, m.spre+k)
			continue
		}
		if strings.Contains(k, "{") {
			return m.brokenAt("bad-substitution", m.secretAt(k),
				fmt.Sprintf("secrets.%s: {item} needs for_each in its table", k))
		}
		m.secret[k] = m.spre + k
		if m.v["secrets."+k+".generate"] == "1" {
			m.ownSecrets = append(m.ownSecrets, m.spre+k)
			continue
		}
		m.secrets = append(m.secrets, m.spre+k)
		m.declared.Secrets = append(m.declared.Secrets, m.spre+k)
		if h := m.v["secrets."+k+".help"]; h != "" {
			m.secretHelp[m.spre+k] = h
		}
	}
	for _, k := range words(m.v["own_secrets"]) {
		switch {
		case k == "mcp_caller":
			return m.brokenAt("reserved-secret", "own_secrets",
				"own_secrets: agentbox makes mcp_caller for a server with caller = true; remove it")
		case slices.Contains(m.ownSecrets, m.spre+k):
			return m.brokenAt("duplicate-secret", "own_secrets",
				fmt.Sprintf("own_secrets: '%s' is two times in own_secrets: keep it one time", k))
		case m.secret[k] != "":
			return m.brokenAt("duplicate-secret", "own_secrets",
				fmt.Sprintf("own_secrets: '%s' is also in [secrets]: keep it in one place", k))
		}
		m.secret[k] = m.spre + k
		m.ownSecrets = append(m.ownSecrets, m.spre+k)
	}
	m.declared.OwnSecrets = m.ownSecrets
	for _, k := range words(m.v["images"]) {
		m.images = append(m.images, Image{Name: k, Ref: m.v["images."+k]})
	}
	m.declared.Images = m.images
	m.servers, _ = strconv.Atoi(m.v["servers.#"])
	if m.servers == 0 {
		return m.brokenAt("no-server", "format", "servers: a module needs at least one [[servers]]")
	}
	for i := range m.servers {
		if m.v[fmt.Sprintf("servers.%d.caller", i)] == "1" {
			m.callerSecret = m.spre + "mcp_caller"
		}
	}
	if m.callerSecret != "" {
		m.secret["mcp_caller"] = m.callerSecret
	}
	m.declared.CallerSecret = m.callerSecret
	if err := m.checkTemplates(); err != nil {
		return err
	}
	if m.format >= 2 {
		return m.checkFormat2()
	}
	return nil
}

// checkTemplates runs step 5: the templates, with no values yet.
func (m *Module) checkTemplates() error {
	r := m.newResolve(nil, Where{})
	err := m.templates(r)
	m.problems = append(m.problems, r.probs...)
	return err
}

func (m *Module) templates(r *resolve) error {
	for _, k := range words(m.v["secrets"]) {
		if !m.has("secrets." + k + ".for_each") {
			continue
		}
		if !strings.Contains(k, "{item}") {
			return m.brokenAt("bad-secret-name", "secrets."+k+".for_each",
				fmt.Sprintf("secrets.%s: a secret with for_each needs {item} in its name", k))
		}
		if _, err := r.itemsOf("secrets." + k + ".for_each"); err != nil {
			return err
		}
		if _, err := r.subst("secrets."+k+".help", m.v["secrets."+k+".help"], "x", true); err != nil {
			return err
		}
	}
	for i := range m.servers {
		p := fmt.Sprintf("servers.%d", i)
		each := false
		if m.has(p + ".for_each") {
			if _, err := r.itemsOf(p + ".for_each"); err != nil {
				return err
			}
			each = true
		}
		if !m.gitRule && !m.has(p+".name") {
			return m.brokenAt("no-server-name", p+".url", p+": a server needs a name")
		}
		if m.v[p+".url"] == "" {
			return m.brokenAt("empty-url", p+".url", p+".url: the URL is empty")
		}
		for _, k := range []string{"name", "url", "description"} {
			if _, err := r.subst(p+"."+k, m.v[p+"."+k], "x", each); err != nil {
				return err
			}
		}
		s := DeclaredServer{
			Name:   m.serverName(i, m.declText(m.v[p+".name"])),
			URL:    m.declText(m.v[p+".url"]),
			Caller: m.v[p+".caller"] == "1",
		}
		if m.has(p + ".for_each") {
			s.ForEach = m.full[m.v[p+".for_each"]]
		}
		m.declared.Servers = append(m.declared.Servers, s)
	}
	for _, k := range words(m.v["egress"]) {
		sub, err := r.subst("egress", k, "", false)
		if err != nil {
			return err
		}
		var warn []string
		if len(sub.unset) > 0 {
			var from []string
			for _, s := range sub.unset {
				if !slices.Contains(from, s) {
					from = append(from, s)
				}
			}
			if strings.HasPrefix(k, ".") {
				warn = append(warn, "domain")
			}
			if p := literalPortRE.FindStringSubmatch(k); p != nil && p[1] != "443" {
				warn = append(warn, "port")
			}
			m.declared.Egress = append(m.declared.Egress, DeclaredEgress{Host: m.declText(k), From: from, Warnings: warn})
			continue
		}
		host, _, _ := strings.Cut(sub.text, ":")
		if strings.HasPrefix(host, ".") {
			warn = append(warn, "domain")
		}
		if ipRE.MatchString(strings.TrimPrefix(host, ".")) {
			warn = append(warn, "ip")
		}
		if i := strings.LastIndexByte(sub.text, ':'); i >= 0 && sub.text[i+1:] != "443" {
			warn = append(warn, "port")
		}
		m.declared.Egress = append(m.declared.Egress, DeclaredEgress{Host: sub.text, Warnings: warn})
	}
	for _, e := range m.declared.Egress {
		if len(e.From) == 0 {
			if err := r.egressOK(e.Host); err != nil {
				return err
			}
		}
	}
	return nil
}

var (
	literalPortRE = regexp.MustCompile(`:([0-9]+)$`)
	ipRE          = regexp.MustCompile(`^[0-9]+(\.[0-9]+)*$`)
)

// shortOK checks a short name of a Setting for the git rules
// (bad-short-name, reserved-short-name).
func (m *Module) shortOK(name string) error {
	at := m.settingAt(name)
	if strings.Contains(name, "__") {
		return m.brokenAt("bad-short-name", at,
			fmt.Sprintf("settings.%s: with git rules, a setting name cannot have \"__\": rename this setting", name))
	}
	for _, glob := range reservedShort {
		if ok, _ := path.Match(glob, name); ok {
			return m.brokenAt("reserved-short-name", at,
				fmt.Sprintf("settings.%s: with git rules, %s is a reserved name: rename this setting", name, name))
		}
	}
	return nil
}

// serverName gives the full name of server i:
// with git rules, the Module name, and "-" and name when the server has a
// name.
func (m *Module) serverName(i int, name string) string {
	if !m.gitRule {
		return name
	}
	if m.has(fmt.Sprintf("servers.%d.name", i)) {
		return m.name + "-" + name
	}
	return m.name
}

// declText gives a template for the declared view:
// {module}, {{ and }} become their text. {item}
// and the Settings stay.
func (m *Module) declText(t string) string {
	var b strings.Builder
	for _, tok := range tokens(t) {
		switch tok.text {
		case "{{":
			b.WriteString("{")
		case "}}":
			b.WriteString("}")
		case "{module}":
			b.WriteString(m.name)
		default:
			b.WriteString(tok.text)
		}
	}
	return b.String()
}

// A Podman name of a Secret from for_each.
var secretNameRE = regexp.MustCompile(`^[A-Za-z0-9_.-]+$`)
