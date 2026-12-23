package manifest

import (
	"context"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"unicode/utf8"

	"github.com/kuza/agentbox/internal/sources"
)

// Host is the port to the files of the host. The Checks file and command
// and the host files use it.
type Host interface {
	// Stat gives the file at path, after links (stat(2)).
	Stat(ctx context.Context, path string) (fs.FileInfo, error)
	// Readable is true when agentbox can read the file at path.
	Readable(ctx context.Context, path string) bool
	// Resolve gives the absolute path with no links of the absolute path.
	Resolve(ctx context.Context, path string) (string, error)
	// LookPath gives the absolute path of the program cmd. A name is looked
	// up in the directories dirs. An absolute path must name a program.
	LookPath(ctx context.Context, dirs []string, cmd string) (string, error)
}

// OSHost is the production Host: the file system of this process.
type OSHost struct{}

// Stat runs os.Stat.
func (OSHost) Stat(_ context.Context, path string) (fs.FileInfo, error) { return os.Stat(path) }

// Readable runs access(2) with R_OK, as the test -r of bash.
func (OSHost) Readable(_ context.Context, path string) bool {
	return syscall.Access(path, 4) == nil // R_OK
}

// Resolve runs filepath.EvalSymlinks.
func (OSHost) Resolve(_ context.Context, path string) (string, error) {
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("%s is not an absolute path", path)
	}
	return filepath.EvalSymlinks(path)
}

// LookPath looks for a regular file that this process can run. It does not
// use a relative directory of dirs: its meaning changes with the directory
// of the process.
func (OSHost) LookPath(_ context.Context, dirs []string, cmd string) (string, error) {
	if filepath.IsAbs(cmd) {
		dirs, cmd = []string{filepath.Dir(cmd)}, filepath.Base(cmd)
	}
	for _, d := range dirs {
		p := filepath.Join(d, cmd)
		if !filepath.IsAbs(d) {
			continue
		}
		if info, err := os.Stat(p); err == nil && info.Mode().IsRegular() && syscall.Access(p, 1) == nil { // X_OK
			return p, nil
		}
	}
	return "", fs.ErrNotExist
}

// Deps are the ports of an Engine.
type Deps struct {
	Host Host
	// Hooks runs the Hooks. With nil, each step of a Hook is a HookFailure.
	Hooks HookRunner
	// Access has the rules of Host access. With nil, Plan refuses each
	// Module that gets an item of Host access.
	Access AccessRules
}

// Engine applies the Settings to a Module. It is safe for concurrent use.
type Engine struct {
	host   Host
	hooks  HookRunner
	access AccessRules
}

// New gives an Engine with the ports d.
func New(d Deps) *Engine { return &Engine{host: d.Host, hooks: d.Hooks, access: d.Access} }

// Settings are the values of the Settings, by their full names. The
// caller leaves out the reserved names (Module.Reserved).
// An empty Text is "not set".
type Settings map[string]Value

// Value is the value of one Setting, as bash gets it (internal/settings).
type Value struct {
	Text string
	// Place is "<file>:<line>" or "environment". An empty Place with a
	// value means the environment.
	Place string
}

// Where is the context of one call.
type Where struct {
	// Base is the directory for relative paths (the Check file). Empty:
	// the directory of the process.
	Base string
	// ConfigFile is the settings file that the message of a missing
	// Setting names.
	ConfigFile string
	// Home is the agentbox home (AB_HOME). A relative host path that the
	// Manifest gives is relative to it. Empty: such a path is refused.
	Home string
	// Path has the directories of PATH, for the Check command.
	Path []string
}

// View is the result of Engine.View: the Module with the values of its
// Settings ("The dump" in tests/manifest/README).
type View struct {
	// Problems are in the order that mcp_load finds them. A Broken
	// problem is the last one: the resolution stops there.
	Problems []Problem

	Description string
	Settings    []SettingView // in the order of the Manifest
	Servers     []Server
	// Secrets are the Podman names of the Secrets that must exist before
	// the start. The Secrets with for_each come after the others.
	Secrets []string
	// ForEachSecrets are the Podman names of the Secrets from for_each.
	ForEachSecrets []string
	SecretHelp     map[string]string // by the Podman name
	// SecretNames gives the Podman name of each local name: the Secrets,
	// the own Secrets and mcp_caller.
	SecretNames  map[string]string
	OwnSecrets   []string
	CallerSecret string
	Images       []Image // after the image pins
	Egress       []string
	// HostAccess are the items of Host access with their resolved values. A
	// menu shows the values that need a confirmation.
	HostAccess []HostAccess

	plan *Plan // for Engine.Plan; nil when there is a problem
	// secretKey gives the local name in the Manifest of each Secret, by its
	// Podman name.
	secretKey map[string]string
}

// SettingView is one Setting with its value.
type SettingView struct {
	Key      string // the full name
	Short    string // the short name, with git rules only
	Value    string // after the default, lowercase and the split of a list
	Place    string // the place of the value: the Settings place, or the line of the default
	Required bool
	List     bool
	Help     string
	Items    []string          // the items of a list Setting
	Fields   map[string]string // the fields of the Check url or url-base
}

// Server is one server of the Module.
type Server struct {
	Name        string
	URL         string
	Caller      bool
	Description string
}

// Status gives the status of mcp_load: 0 usable, 1 a Setting is missing or
// fails its Check (take away), 2 broken (keep). A Broken problem wins.
func (v View) Status() int {
	status := 0
	for _, p := range v.Problems {
		if p.Kind == Broken {
			return 2
		}
		status = 1
	}
	return status
}

// Message gives the message of the problem that mcp_load gives in
// MCP_PROBLEM: the Broken problem, else the first problem. Empty at
// status 0.
func (v View) Message() string {
	for _, p := range v.Problems {
		if p.Kind == Broken {
			return p.Text
		}
	}
	if len(v.Problems) > 0 {
		return v.Problems[0].Text
	}
	return ""
}

// View applies the Settings s to the Module m (steps 6 to 11 of "The error"
// in tests/manifest/README). It never runs code of the Module. A Module
// with a Load problem gives that problem.
func (e *Engine) View(ctx context.Context, m *Module, s Settings, w Where) View {
	if len(m.problems) > 0 {
		return View{Problems: m.Problems()}
	}
	r := m.newResolve(e.host, w)
	view := View{
		Description:  m.description,
		SecretHelp:   map[string]string{},
		SecretNames:  map[string]string{},
		OwnSecrets:   slices.Clone(m.ownSecrets),
		CallerSecret: m.callerSecret,
		Images:       slices.Clone(m.images),
		secretKey:    map[string]string{},
	}
	for k, v := range m.secretHelp {
		view.SecretHelp[k] = v
	}
	for k, v := range m.secret {
		view.SecretNames[k] = v
		view.secretKey[v] = k
	}
	view.Secrets = append(view.Secrets, m.secrets...)
	// The steps stop with errStop only, at a Broken problem in r.probs.
	_ = r.view(ctx, s, &view)
	view.Problems = r.probs
	if len(view.Problems) > 0 {
		view.plan = nil
	}
	return view
}

// setting adds a Setting problem (missing-setting, empty-field, or a
// Check) of the full name key.
func (r *resolve) setting(code, key, text string) {
	r.probs = append(r.probs, Problem{Code: code, Key: key, Kind: Setting, Effect: TakeAway, Text: text})
}

func (r *resolve) hasProblem(key, code string) bool {
	for _, p := range r.probs {
		if p.Key == key && p.Code == code {
			return true
		}
	}
	return false
}

// missing adds the problem missing-setting of key, one time.
func (r *resolve) missing(key string) {
	if r.hasProblem(key, "missing-setting") {
		return
	}
	r.setting("missing-setting", key, fmt.Sprintf("it needs %s in %s (agentbox setup)", key, r.where.ConfigFile))
}

// emptyField adds the problem empty-field for the empty field
// "<full name>.<field>" that the text at path uses, one time for each
// Setting.
func (r *resolve) emptyField(empty, path string) {
	k, f, _ := strings.Cut(empty, ".")
	if !r.hasProblem(k, "empty-field") {
		r.setting("empty-field", k, fmt.Sprintf("%s: %s: the value gives no %s for %s (empty-field)", r.place[k], k, f, path))
	}
}

func (r *resolve) view(ctx context.Context, s Settings, view *View) error {
	m := r.m
	place := r.place
	// Step 6: the values and their Checks.
	for _, k := range m.settings {
		short := k
		if m.gitRule {
			short = m.short[k]
		}
		val := s[k].Text
		at := s[k].Place
		if at == "" {
			at = "environment"
		}
		if val == "" {
			val = m.v["settings."+short+".default"]
			at = m.placeOf(m.l["settings."+short+".default"])
			r.deflt[k] = true
		}
		place[k] = at
		if m.v["settings."+short+".lowercase"] == "1" {
			val = sources.ASCIILower(val)
		}
		sv := SettingView{Key: k, Place: at, Required: m.required[k], List: m.list[k], Help: m.help[k]}
		if m.gitRule {
			sv.Short = short
		}
		items := []string{val}
		if m.list[k] {
			// An array of config.toml gives its items joined with a
			// comma. The environment can give spaces, commas and new
			// lines. Each item one time.
			items = nil
			for _, it := range strings.FieldsFunc(val, func(c rune) bool {
				return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ','
			}) {
				if !slices.Contains(items, it) {
					items = append(items, it)
				}
			}
			r.items[k] = items
			sv.Items = items
			val = strings.Join(items, ",")
		}
		r.value[k] = val
		sv.Value = val
		switch {
		case val == "":
			if m.required[k] {
				r.missing(k)
				r.failed[k] = true
			} else if m.v["settings."+short+".not_empty"] == "1" {
				r.setting("not-empty", k, fmt.Sprintf("%s: %s: the list is empty: give at least one item (not-empty)", at, k))
				r.failed[k] = true
			}
		case m.format >= 2 && !utf8.ValidString(val):
			// The input of a Hook is JSON. There, each such byte becomes the
			// same character, so two values would give one input.
			r.setting("not-utf8", k, fmt.Sprintf("%s: %s: the value has bytes that are not UTF-8 (not-utf8)", at, k))
			r.failed[k] = true
		case m.checked(short):
			var fields map[string]string
			failed := false
			for _, it := range items {
				c, f, why := r.runChecks(ctx, k, short, it)
				if why == "" {
					fields = f
					continue
				}
				if m.list[k] {
					why = "'" + shownText(it) + "': " + why
				}
				r.setting(c, k, fmt.Sprintf("%s: %s: %s (%s)", at, k, why, c))
				r.failed[k] = true
				failed = true
				break
			}
			if !failed && !m.list[k] && fields != nil {
				sv.Fields = fields
				for f, fv := range fields {
					r.field[k+"."+f] = fv
				}
			}
		}
		view.Settings = append(view.Settings, sv)
	}
	// Step 7: the Secrets with for_each of a list that passed its Check,
	// also at status 1: setup shows them.
	for _, k := range words(m.v["secrets"]) {
		fe, ok := m.v["secrets."+k+".for_each"]
		if !ok || r.failed[m.full[fe]] {
			continue
		}
		items, err := r.itemsOf("secrets." + k + ".for_each")
		if err != nil {
			return err
		}
		for _, it := range items {
			sub, err := r.subst("secrets."+k+".for_each", k, it, true)
			if err != nil {
				return err
			}
			name := sub.text
			if _, taken := view.SecretNames[name]; taken || !secretNameRE.MatchString(name) {
				return r.brokenAt("bad-secret-name", "secrets."+k+".for_each",
					fmt.Sprintf("secrets.%s: '%s' is not a secret name, or another secret has it", k, name))
			}
			view.SecretNames[name] = m.spre + name
			view.secretKey[m.spre+name] = k
			view.Secrets = append(view.Secrets, m.spre+name)
			view.ForEachSecrets = append(view.ForEachSecrets, m.spre+name)
			help := m.v["secrets."+k+".help"]
			if help == "" {
				continue
			}
			sub, err = r.subst("secrets."+k+".help", help, it, true)
			if err != nil {
				return err
			}
			view.SecretHelp[m.spre+name] = sub.text
		}
	}
	// Steps 8 to 10: the servers. After a failed Check, the servers only
	// add their missing Settings: the menu then shows all of them.
	nfailed := len(r.probs)
	names := map[string]bool{}
	for i := range m.servers {
		p := fmt.Sprintf("servers.%d", i)
		items, each := []string{""}, false
		if fe, ok := m.v[p+".for_each"]; ok {
			// A list that failed its Check gives no servers.
			if r.failed[m.full[fe]] {
				continue
			}
			each = true
			var err error
			if items, err = r.itemsOf(p + ".for_each"); err != nil {
				return err
			}
		}
		for _, it := range items {
			nameSub, err := r.subst(p+".name", m.v[p+".name"], it, each)
			if err != nil {
				return err
			}
			name := m.serverName(i, nameSub.text)
			urlSub, err := r.subst(p+".url", m.v[p+".url"], it, each)
			if err != nil {
				return err
			}
			// A Setting with no value in a name or URL is missing
			// (status 1). A Setting that failed its Check is not missing.
			if unset := append(nameSub.unset, urlSub.unset...); len(unset) > 0 {
				for _, k := range unset {
					if !r.failed[k] {
						r.missing(k)
					}
				}
				continue
			}
			// Load refused a URL that is "" in the file. Thus an empty URL
			// here comes from an empty field of a Setting with a value:
			// that Setting fails, one time.
			if urlSub.text == "" {
				r.emptyField(urlSub.empty, p+".url")
				continue
			}
			if nfailed > 0 {
				continue
			}
			at, spath, note := p+".name", p+".name", ""
			if !m.has(at) {
				at, spath, note = p+".url", p, " (a server with no name has the module name)"
			}
			if !nameRE.MatchString(name) || m.gitRule && (strings.Contains(name, "--") || strings.HasSuffix(name, "-")) {
				why := "use lowercase letters, digits and -"
				if m.gitRule {
					why += ", with no -- and no - at the end"
				}
				return r.brokenAt("bad-server-name", at, fmt.Sprintf("%s: '%s' is not a server name: %s", spath, name, why))
			}
			if names[name] {
				return r.brokenAt("duplicate-server", at, fmt.Sprintf("%s: the server '%s' is in the manifest two times%s", spath, name, note))
			}
			names[name] = true
			desc, at := m.description, "description"
			if d, ok := m.v[p+".description"]; ok {
				sub, err := r.subst(p+".description", d, it, each)
				if err != nil {
					return err
				}
				desc, at = sub.text, p+".description"
			}
			// The name check refuses a | in a name.
			if strings.Contains(urlSub.text, "|") || strings.Contains(desc, "|") {
				if strings.Contains(urlSub.text, "|") {
					at = p + ".url"
				}
				return r.brokenAt("pipe-in-server", at, at+": a server cannot have a | in its URL or description")
			}
			view.Servers = append(view.Servers, Server{Name: name, URL: urlSub.text, Caller: m.v[p+".caller"] == "1", Description: desc})
		}
	}
	if err := r.format2(ctx, view); err != nil {
		return err
	}
	if len(r.probs) > 0 {
		return nil
	}
	// Step 11: the egress hosts. A Setting that is not set gives no host.
	for _, k := range words(m.v["egress"]) {
		sub, err := r.subst("egress", k, "", false)
		if err != nil {
			return err
		}
		if len(sub.unset) > 0 {
			continue
		}
		if err := r.egressOK(sub.text); err != nil {
			return err
		}
		view.Egress = append(view.Egress, sub.text)
	}
	return nil
}
