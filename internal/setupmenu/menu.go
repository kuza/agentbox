package setupmenu

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/gitsource"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/oldfiles"
	"github.com/kuza/agentbox/internal/settings"
)

// ConfigKeys are the keys of agentbox in config.toml, in the order of
// CONFIG_KEYS of lib/config.sh. The note about the environment names them
// in this order.
var ConfigKeys = []string{"AB_MCP", "AB_EGRESS", "AB_FORWARD", "AB_LLM_LOCAL_PORT", "AB_SKILLS", "AB_SKILLS_DIR",
	"AB_PI_EXTENSIONS", "AB_UPDATE_EVERY", "AB_SERVICES", "AB_ENV_DIR", "AB_CHECK_UPDATES", "AB_GRAPHIFY_EXTRAS",
	"AB_TRIVY", "AB_PYTHON_VERSIONS", "AB_GO_VERSION", "AB_GOLANGCI_LINT_VERSION", "AB_WARNINGS_ASK"}

// nameRE is the rule of the names of Modules (AB_NAME_RE, lib/paths.sh).
var nameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)

// Paths are the places of the menu (lib/paths.sh and lib/config.sh).
type Paths struct {
	// Places are the places of the sections of Model. Home is the
	// directory of your files (AB_HOME_DIR).
	Places
	// ScriptDir is the directory of agentbox (SCRIPT_DIR): the shared
	// Modules, config.toml.example and the schemas.
	ScriptDir string
	// ConfigFile is the settings file (CONFIG_FILE), and ConfigOld the
	// settings file of v0.1.x (CONFIG_OLD_FILE).
	ConfigFile, ConfigOld string
	// ABConfig is the value of AB_CONFIG.
	ABConfig string
}

func (p Paths) localDir() string   { return filepath.Join(p.Home, "mcp.local") }
func (p Paths) sourcesDir() string { return filepath.Join(p.Home, "mcp-modules.local.d") }
func (p Paths) gitDir() string     { return filepath.Join(p.Home, "mcp.git") }
func (p Paths) gitData() string    { return filepath.Join(p.Home, "mcp.git.d") }
func (p Paths) sharedDir() string  { return filepath.Join(p.ScriptDir, "mcp") }
func (p Paths) configSchema() string {
	return filepath.Join(p.SchemaDir, "config.toml")
}

// Secrets is the port to the Podman Secrets.
type Secrets interface {
	// List gives the names of the Secrets that exist.
	List() (map[string]bool, error)
	// Store creates the Secret <name> with <value>, or replaces it.
	Store(name string, value []byte) error
}

// Script runs the code of a Script module (its mcp.sh) in bash, until
// Script modules stop loading. places are the places where the menu reads
// the Module (MCP_DIRS), and s has the values of its Settings as the menu
// has them now.
type Script interface {
	// Check gives what the mcp_check of the Module finds (mcp_bind_check
	// of lib/mcp.sh), or "" when it finds nothing.
	Check(name string, places []string, s manifest.Settings) string
	// SecretValue gives the value of the Secret from mcp_secret_value.
	// ok false: the code cannot make the value.
	SecretValue(name string, places []string, secret, typed string, s manifest.Settings) (value string, ok bool)
}

// Ports are the parts of the menu outside this package.
type Ports struct {
	Secrets Secrets
	Script  Script
	// Allow runs the item "a" for the Module from git <name>: the consent
	// screen or the update screen, and the install after a yes
	// (gitsource.Sync.Allow). abMCP is AB_MCP for the install message. It
	// gives the status of a signal that stopped it, or 0.
	Allow func(name, abMCP string) int
}

// Menu is the state of the line menu of agentbox setup (the SETUP_*
// variables of the bash menu before ticket 23).
type Menu struct {
	paths Paths
	ports Ports
	in    LineReader
	out   io.Writer
	errw  io.Writer

	// convert is the state of the conversion of the old files of v0.1.x
	// at the start of the menu.
	convert oldfiles.State
	engine  *manifest.Engine
	sync    *gitsource.Sync

	// file has the values of config.toml ("set <value>" or "unset"), at
	// their places (<file>:<line>), and pending the changes.
	file, at, pending map[string]string
	// secrets has the Secrets to store, and has the Secrets that exist.
	secrets map[string]string
	has     map[string]bool
	// setupErr is the error of config.toml.
	setupErr string
	// lists are the list Settings of the Modules.
	lists map[string]bool

	// The caches of the section of the Modules (modules.go).
	infos    map[string]*modInfo
	problems map[string]string
	git      map[string]*gitEntry

	// first is the number of the first entry of Model.
	first int
	// gitItems: the menu shows an item "a <number>".
	gitItems bool
	// oldFiles is the number of old files that can go, or -1: no item "o".
	oldFiles int
	model    *Model
	// temps are the temporary files of the save that runs (save.go).
	temps *tempFiles
}

// NewMenu makes the menu. convert is the state of the conversion of the
// old files at the start.
func NewMenu(p Paths, ports Ports, convert oldfiles.State, in LineReader, out, errw io.Writer) *Menu {
	return &Menu{
		paths: p, ports: ports, in: in, out: out, errw: errw, convert: convert,
		engine: manifest.New(manifest.Deps{Host: manifest.OSHost{}}),
		sync:   gitsource.New(p.Home, p.ScriptDir, out, errw),
		file:   map[string]string{}, at: map[string]string{}, pending: map[string]string{},
		secrets: map[string]string{}, has: map[string]bool{}, lists: map[string]bool{},
		infos: map[string]*modInfo{}, problems: map[string]string{}, oldFiles: -1, first: 1,
	}
}

func (mn *Menu) say(format string, a ...any) { fmt.Fprintf(mn.out, format+"\n", a...) }

// env gives the value of key in the environment.
func (mn *Menu) env(key string) (string, bool) { return os.LookupEnv(key) }

// Run runs the menu until "s" saves the changes, or "q" ends it. It gives
// the exit status: 0, or the status of a signal that stopped the item "a".
func (mn *Menu) Run() int {
	mn.prime()
	for {
		mn.show()
		reply, ok := mn.read("> ")
		if !ok {
			reply = "q"
		}
		reply = trimSpace(reply)
		if cmd, n, ok := commandNumber(reply); ok {
			if status := mn.act(n, cmd); status != 0 {
				return status
			}
			continue
		}
		switch reply {
		case "s":
			if mn.save() {
				return 0
			}
		case "q":
			if !mn.changed() {
				return 0
			}
			if r, ok := mn.read("quit without saving the changes? [y/N] "); !ok || yes(r) {
				return 0
			}
		case "o":
			if mn.oldFiles >= 0 {
				mn.removeOldFiles()
			} else {
				mn.hint()
			}
		case "g":
			if status := mn.addFromGit(); status != 0 {
				return status
			}
		case "":
		default:
			mn.hint()
		}
	}
}

// commandNumber splits "<number>", "e <number>", "e<number>", "a <number>"
// and "a<number>".
func commandNumber(reply string) (cmd, n string, ok bool) {
	digits := func(s string) bool { return s != "" && strings.Trim(s, "0123456789") == "" }
	if digits(reply) {
		return "", reply, true
	}
	if len(reply) > 1 && (reply[0] == 'e' || reply[0] == 'a') {
		rest := reply[1:]
		rest = strings.TrimPrefix(rest, " ")
		if digits(rest) {
			return reply[:1], rest, true
		}
	}
	return "", "", false
}

func yes(reply string) bool { return strings.HasPrefix(reply, "y") || strings.HasPrefix(reply, "Y") }

// read writes the prompt, and reads one line. The prompt shows with piped
// input too. ok false: the input ended.
func (mn *Menu) read(prompt string) (string, bool) {
	io.WriteString(mn.out, prompt)
	return mn.in.ReadLine()
}

// readHidden is read with no echo at a terminal (read -s -p of bash). A
// HiddenReader writes the prompt after the echo is off. After the reply,
// it writes a new line.
func (mn *Menu) readHidden(prompt string) (string, bool) {
	var reply string
	var ok bool
	if h, isHidden := mn.in.(HiddenReader); isHidden {
		reply, ok = h.ReadHidden(prompt, mn.out)
	} else {
		io.WriteString(mn.out, prompt)
		reply, ok = mn.in.ReadLine()
	}
	if ok {
		io.WriteString(mn.out, "\n")
	}
	return reply, ok
}

// changed is true when the menu has changes that are not saved.
func (mn *Menu) changed() bool { return len(mn.pending)+len(mn.secrets) > 0 }

// hint names the commands of the menu, for a reply that is not one.
func (mn *Menu) hint() {
	h := "a number, e <number>"
	if mn.gitItems {
		h += ", a <number>"
	}
	h += ", g"
	if mn.oldFiles >= 0 {
		h += ", o"
	}
	mn.say("%s, s or q", h)
}

// --- The values --------------------------------------------------------------

// fileValue gives the value of key in config.toml: "set <value>" or
// "unset". The environment does not count here.
func (mn *Menu) fileValue(key string) string {
	if v := mn.file[key]; v != "" {
		return v
	}
	return "unset"
}

// current gives the value of key with the changes: "set <value>" or
// "unset".
func (mn *Menu) current(key string) string {
	if c, ok := mn.pending[key]; ok {
		return c
	}
	return mn.fileValue(key)
}

// get gives the value of key with the changes, or def when it is not set.
func (mn *Menu) get(key, def string) string {
	if c := mn.current(key); strings.HasPrefix(c, "set") {
		return strings.TrimPrefix(c, "set ")
	}
	return def
}

// prime fills the caches: the state of the Modules from git, one read of
// config.toml for the keys of agentbox and of each Module, and the
// Secrets that exist (setup_prime). It runs at the start, after the item
// "a" and after a save.
func (mn *Menu) prime() {
	mn.lists = map[string]bool{}
	mn.gitPrime()
	keys := slices.Clone(ConfigKeys)
	for _, n := range mn.moduleNames() {
		in := mn.info(n)
		if in.bad {
			continue
		}
		// A reserved name is not read.
		keys = append(keys, in.notReserved(in.config)...)
		for _, k := range in.lists {
			mn.lists[k] = true
		}
	}
	mn.setupErr = ""
	values := map[string]settings.Value{}
	if isFile(mn.paths.ConfigFile) {
		res, err := settings.Load(settings.Request{Schema: mn.paths.configSchema(), File: mn.paths.ConfigFile, Keys: keys})
		var bad *settings.BadFile
		switch {
		case asBadFile(err, &bad):
			mn.setupErr = strings.Join(bad.Messages, "\n")
		case err != nil:
			mn.setupErr = "agentbox internal settings-read: " + err.Error() + "\nerror: " + mn.paths.ConfigFile + ": the TOML reader failed"
		default:
			for _, v := range res.Values {
				values[v.Key] = v
			}
		}
	}
	for _, k := range keys {
		if v, ok := values[k]; ok {
			mn.file[k] = "set " + v.Value
			if v.Place != "" {
				mn.at[k] = v.Place
			}
		} else {
			mn.file[k] = "unset"
		}
	}
	// Again, now with the values of config.toml: the Secrets of a Module
	// can follow a Setting (github: GH_OWNERS).
	mn.infos = map[string]*modInfo{}
	// Read anew after each save. A failed list marks none, and the menu
	// still works on config.toml.
	if ids, err := mn.ports.Secrets.List(); err == nil {
		for k := range ids {
			mn.has[k] = true
		}
	} else {
		fmt.Fprintln(mn.errw, "agentbox setup: cannot list the Podman secrets; they show as MISSING")
	}
}

// show writes the menu (setup_show).
func (mn *Menu) show() {
	mcp := strings.ReplaceAll(mn.get("AB_MCP", ""), ",", " ")
	var b strings.Builder
	b.WriteString("\nagentbox setup: " + mn.paths.ConfigFile)
	if mn.changed() {
		b.WriteString(" (changed, not saved)")
	}
	b.WriteString("\n")
	if mn.setupErr != "" {
		fmt.Fprintf(&b, "  Setup cannot read %s:\n%s\n  Setup cannot save changes to settings until it can read the file.\n", mn.paths.ConfigFile, mn.setupErr)
	}
	io.WriteString(mn.out, b.String())
	mn.gitItems = false
	var envKeys []string
	entries := mn.entries()
	for i, name := range entries {
		n := i + 1
		if i == 0 {
			io.WriteString(mn.out, "MCP servers (AB_MCP; context7 is always on)\n")
		}
		mark := "[ ]"
		if inList(name, mcp) {
			mark = "[x]"
		}
		var text, status, gitLine string
		if _, ok := mn.git[name]; ok {
			gitLine = mn.gitLine(name, strconv.Itoa(n))
			if _, has := mn.gitItem(name); has {
				mn.gitItems = true
			}
		}
		in := mn.info(name)
		if t, ok := mn.gitText(name); ok {
			text = t
		} else if !in.bad {
			text = in.desc
			switch g := mn.gitState(name); g {
			case "not allowed yet", "no consent":
				text = prefixed("(not allowed yet)", text)
			case "update waits":
				text = prefixed("(update waits)", text)
			case "", "removed":
				if dir, ok := mn.find(name, mn.defaultPlaces()); ok && mn.kind(dir) == "local" {
					text = "(yours) " + text
				}
			}
			mn.problem(name)
			status = mn.moduleStatus(name, strconv.Itoa(n))
			envKeys = append(envKeys, in.notReserved(in.config)...)
		} else {
			text = "(" + mn.reason(name) + ")"
		}
		if !nameRE.MatchString(name) {
			mark, text, status, gitLine = "[-]", "cannot be used: names are a-z, 0-9 and - only", "", ""
		}
		io.WriteString(mn.out, fmt.Sprintf("%3d %s %s %s\n", n, mark, padBytes(name, 14), text))
		if gitLine != "" {
			io.WriteString(mn.out, "        "+gitLine+"\n")
		}
		if status != "" {
			io.WriteString(mn.out, "        "+status+"\n")
		}
	}
	mn.first = len(entries) + 1
	if err := mn.newModel(); err == nil {
		_ = WriteSections(mn.out, mn.model)
	} else {
		fmt.Fprintf(mn.errw, "agentbox setup: %v\n", err)
	}
	env := ""
	for _, k := range append(slices.Clone(ConfigKeys), envKeys...) {
		if _, ok := mn.env(k); ok {
			env += " " + k
		}
	}
	io.WriteString(mn.out, "  g  Add a module from git\n")
	mn.oldFiles = -1
	if count := mn.oldFilesCount(); count > 0 {
		mn.oldFiles = count
		word := "files"
		if count == 1 {
			word = "file"
		}
		mn.say("  o  Remove the old files of v0.1.x (%d %s)", count, word)
	}
	if env != "" {
		mn.say("Note: set in your environment, which wins over config.toml:%s", env)
	}
	cmds := "number: toggle or edit; e <number>: settings and secrets of a module"
	if mn.gitItems {
		cmds += "; a <number>: install or allow a module from git"
	}
	cmds += "; g: add a module from git"
	if mn.oldFiles >= 0 {
		cmds += "; o: remove the old files"
	}
	mn.say("%s; s: save; q: quit", cmds)
}

// newModel makes the Model of the other sections, with the maps of the
// menu. It reads the description files again.
func (mn *Menu) newModel() error {
	m, err := New(mn.paths.Places, mn.first, mn.file, mn.pending)
	if err != nil {
		return err
	}
	mn.model = m
	return nil
}

// prefixed gives "<mark> <text>", or the mark alone for an empty text.
func prefixed(mark, text string) string {
	if text == "" {
		return mark
	}
	return mark + " " + text
}

// padBytes pads s with spaces to n bytes, as %-14s of bash.
func padBytes(s string, n int) string {
	if len(s) < n {
		return s + strings.Repeat(" ", n-len(s))
	}
	return s
}

// act acts on the entry with the number n (setup_act). cmd is "", "e" or
// "a". An entry of Model, or a number that is no entry, goes to Model. It
// gives the status of a signal that stopped the item "a", or 0.
func (mn *Menu) act(n, cmd string) int {
	t := strings.TrimLeft(n, "0")
	num, err := strconv.Atoi("0" + t)
	if t == "" || len(t) > 9 || err != nil || num >= mn.first {
		mn.modelAct(n, cmd)
		return 0
	}
	entries := mn.entries()
	if num > len(entries) {
		mn.say("no entry %s", n)
		return 0
	}
	return mn.moduleAct(entries[num-1], n, cmd)
}

// modelAct acts on an entry of Model, and asks its questions.
func (mn *Menu) modelAct(n, cmd string) {
	if mn.model == nil {
		if err := mn.newModel(); err != nil {
			fmt.Fprintf(mn.errw, "agentbox setup: %v\n", err)
			return
		}
	}
	_ = RunAct(mn.model, n, cmd, mn.in, mn.out)
}

// isFile is the test -f of bash.
func isFile(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular()
}

// firstLine gives the text up to the first new line.
func firstLine(s string) string {
	line, _, _ := strings.Cut(s, "\n")
	return line
}

// ctx is the context of the calls of the Engine. The menu has no time
// limit.
var ctx = context.Background()
