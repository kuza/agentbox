// Package setupmenu has the menu of "agentbox setup". The menu has these
// parts:
//
//   - Menu (menu.go) is the loop of the line mode: it shows the menu,
//     reads the commands, and has the items "a", "g", "o", "s" and "q".
//   - The section of the Modules (modules.go): the Modules, their Settings
//     and their Secrets, and the Modules from git.
//   - Model (this file) has the other sections: the skill Sources
//     (AB_SKILLS), the pi extension Sources (AB_PI_EXTENSIONS), the Egress
//     groups (AB_EGRESS) and the other Settings of agentbox. The line
//     view (line.go) shows it.
//
// Before ticket 23, the loop and the section of the Modules were in bash
// (lib/setup.sh). The text of the menu is the text of the bash menu.
//
// A change is a string, as in the bash menu: "set <value>" or "unset".
// The file map has the value of each key in config.toml, and the pending
// map has the changes that are not saved yet. A key that is not in the
// file map is not set. Menu and Model share the two maps.
package setupmenu

import (
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/oldfiles"
	"github.com/kuza/agentbox/internal/sources"
)

// The kinds of the entries, in the order of the sections.
const (
	KindSkill  = "skill"
	KindPiExt  = "piext"
	KindEgress = "egress"
	KindOther  = "other"
)

// The header of each section.
var headers = map[string]string{
	KindSkill:  "Skill sources (AB_SKILLS)",
	KindPiExt:  "pi extensions (AB_PI_EXTENSIONS; code that pi runs: read it first)",
	KindEgress: "Hosts the agent may reach (AB_EGRESS)",
	KindOther:  "Other settings",
}

// The kinds of the other Settings.
const (
	// Flag is on (1) or not set.
	Flag = "flag"
	// FlagOn is a flag that is on when it is not set.
	FlagOn = "flagon"
	// Value is a value that you type.
	Value = "value"
)

// Setting is one entry of the section "Other settings".
type Setting struct {
	Key, Kind, Text string
}

// Other has the entries of the section "Other settings", in their order.
var Other = []Setting{
	{"AB_TRIVY", Flag, "Trivy in the box (rebuilds the image)"},
	{"AB_SERVICES", Value, "your dev containers the agent may reach, e.g. redis postgres"},
	{"AB_FORWARD", Value, "services outside the box, e.g. db=db.test.example:5432"},
	{"AB_LLM_LOCAL_PORT", Value, "port of a model server on 127.0.0.1 of this computer, e.g. 8080"},
	{"AB_PYTHON_VERSIONS", Value, "Python versions in the image, e.g. 3.12 3.13"},
	{"AB_GO_VERSION", Value, "Go version in the image (empty: latest)"},
	{"AB_GOLANGCI_LINT_VERSION", Value, "golangci-lint version (empty: latest)"},
	{"AB_GRAPHIFY_EXTRAS", Value, "graphify extras, e.g. [terraform]"},
	{"AB_UPDATE_EVERY", Value, "seconds between update checks (default 21600)"},
	{"AB_CHECK_UPDATES", FlagOn, "update checks before a session (images, skills, modules from git)"},
}

// Keys gives the keys that Model changes, in a fixed order.
func Keys() []string {
	keys := []string{"AB_SKILLS", "AB_PI_EXTENSIONS", "AB_EGRESS"}
	for _, s := range Other {
		keys = append(keys, s.Key)
	}
	return keys
}

// Places are the directories that the sections read. Each list of
// directories has your directory first, then the shared one.
type Places struct {
	// SchemaDir is the directory of the TOML schemas (lib/toml-schema).
	SchemaDir string
	// Home is the directory of your files (AB_HOME_DIR).
	Home string
	// EgressDefault is the list of Egress groups when AB_EGRESS is not
	// set.
	EgressDefault string
	Skills        []string
	PiExtensions  []string
	Egress        []string
}

// entry is one line of the sections.
type entry struct {
	kind, name string
	setting    Setting
}

// question is the focus of a question for the value of a key.
type question struct {
	key, text string
}

// Model is the state of the sections: the entries, the values of the file,
// the changes, and the focus. The focus is the menu or a question.
type Model struct {
	places  Places
	first   int
	entries []entry
	file    map[string]string
	pending map[string]string
	finder  *sources.Finder
	focus   *question
}

// New makes the Model of the sections. first is the number of the first
// entry: the entries of the Modules come before it. file and pending are
// the maps of the menu: Model reads them and changes only its keys in
// pending. A nil map is an empty map.
func New(p Places, first int, file, pending map[string]string) (*Model, error) {
	finder, err := sources.NewFinder(p.Home, nil)
	if err != nil {
		return nil, err
	}
	if file == nil {
		file = map[string]string{}
	}
	if pending == nil {
		pending = map[string]string{}
	}
	m := &Model{places: p, first: first, file: file, pending: pending, finder: finder}
	for _, kind := range []string{KindSkill, KindPiExt, KindEgress} {
		for _, n := range m.names(m.dirs(kind)) {
			m.entries = append(m.entries, entry{kind: kind, name: n})
		}
	}
	for _, s := range Other {
		m.entries = append(m.entries, entry{kind: KindOther, name: s.Key, setting: s})
	}
	return m, nil
}

func (m *Model) dirs(kind string) []string {
	switch kind {
	case KindSkill:
		return m.places.Skills
	case KindPiExt:
		return m.places.PiExtensions
	}
	return m.places.Egress
}

// names gives the names of <dir>/*.toml of each directory, sorted, each
// one time, and each old file <name>.conf of your directory that is not
// converted. The order is the order of the bytes.
func (m *Model) names(dirs []string) []string {
	seen := map[string]bool{}
	for i, d := range dirs {
		for _, f := range listDir(d, ".toml") {
			seen[f] = true
		}
		if i == 0 {
			for _, f := range listDir(d, ".conf") {
				if oldfiles.Pending(m.finder.Listed, d+"/"+f+".conf") {
					seen[f] = true
				}
			}
		}
	}
	out := make([]string, 0, len(seen))
	for n := range seen {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}

// Pending gives the changes of the keys of Model: "set <value>" or
// "unset" for each changed key.
func (m *Model) Pending() map[string]string {
	out := map[string]string{}
	for _, k := range Keys() {
		if v, ok := m.pending[k]; ok {
			out[k] = v
		}
	}
	return out
}

// Focus gives the key of the question that has the focus. false: the
// focus is on the menu.
func (m *Model) Focus() (string, bool) {
	if m.focus == nil {
		return "", false
	}
	return m.focus.key, true
}

// fileValue gives the value of key in the file: "set <value>" or "unset".
func (m *Model) fileValue(key string) string {
	if v, ok := m.file[key]; ok && v != "" {
		return v
	}
	return "unset"
}

// get gives the value of key with the changes, or def when it is not set.
func (m *Model) get(key, def string) string {
	c, ok := m.pending[key]
	if !ok {
		c = m.fileValue(key)
	}
	if strings.HasPrefix(c, "set") {
		return strings.TrimPrefix(c, "set ")
	}
	return def
}

// record keeps a change of key. A change that gives the value of the file
// again is no change.
func (m *Model) record(key, change string) {
	if change == m.fileValue(key) {
		delete(m.pending, key)
		return
	}
	m.pending[key] = change
}

// recordList keeps a list key that a toggle changed to list. It is no
// change when it names the items of the file, or the items of def when
// the file does not set the key.
func (m *Model) recordList(key, list, def string) {
	f := m.fileValue(key)
	switch {
	case strings.HasPrefix(f, "set") && sameSet(strings.TrimPrefix(f, "set "), list):
		delete(m.pending, key)
	case f == "unset" && sameSet(def, list):
		delete(m.pending, key)
	default:
		m.pending[key] = "set " + list
	}
}

// listKey gives the list key and its default for a kind of entry.
func (m *Model) listKey(kind string) (key, def string) {
	switch kind {
	case KindSkill:
		return "AB_SKILLS", ""
	case KindPiExt:
		return "AB_PI_EXTENSIONS", ""
	}
	return "AB_EGRESS", m.places.EgressDefault
}

// list gives the items of a list key, with spaces for the commas.
func (m *Model) list(kind string) string {
	key, def := m.listKey(kind)
	return strings.ReplaceAll(m.get(key, def), ",", " ")
}

// Item is one line of the sections, for a view.
type Item struct {
	Number int
	// Section is the header of the section of the item.
	Section string
	// Mark is "[x]", "[ ]", "[-]" (a name that agentbox cannot use) or
	// three spaces (a value).
	Mark string
	// Name is empty for the other Settings.
	Name string
	Text string
}

// Items gives the lines of the sections. It reads the description files.
func (m *Model) Items() []Item {
	items := make([]Item, 0, len(m.entries))
	for i, e := range m.entries {
		it := Item{Number: m.first + i, Section: headers[e.kind], Name: e.name}
		switch e.kind {
		case KindOther:
			it.Name = ""
			it.Mark, it.Text = m.otherLine(e.setting)
		default:
			it.Mark = "[ ]"
			if inList(e.name, m.list(e.kind)) {
				it.Mark = "[x]"
			}
			it.Text = m.describe(e.kind, e.name)
			if !sources.NameRE.MatchString(e.name) {
				it.Mark, it.Text = "[-]", "cannot be used: names are a-z, 0-9 and - only"
			}
		}
		items = append(items, it)
	}
	return items
}

func (m *Model) otherLine(s Setting) (mark, text string) {
	switch s.Kind {
	case Flag, FlagOn:
		mark = "[ ]"
		if m.get(s.Key, "") == "1" || (s.Kind == FlagOn && m.get(s.Key, "1") != "0") {
			mark = "[x]"
		}
		return mark, s.Key + ": " + s.Text
	}
	return "   ", s.Key + "=" + m.get(s.Key, "") + "  (" + s.Text + ")"
}

// Act acts on the entry with the number that the text n gives: a toggle,
// or a question for a value. cmd is "", "e" or "a". It gives the messages
// to show. After Act, a question can have the focus (Focus).
func (m *Model) Act(n, cmd string) []string {
	m.focus = nil
	i, ok := m.index(n)
	if !ok {
		return []string{"no entry " + n}
	}
	e := m.entries[i]
	switch {
	case cmd == "a":
		return []string{"  a is for the modules from git; " + n + " is not one"}
	case cmd != "":
		return []string{"  e is for MCP modules; " + n + " is not one"}
	case e.kind != KindOther && !sources.NameRE.MatchString(e.name):
		return []string{"  '" + e.name + "' cannot be used: run.sh takes names of a-z, 0-9 and - only; rename its file"}
	}
	if e.kind != KindOther {
		list := m.list(e.kind)
		key, def := m.listKey(e.kind)
		m.recordList(key, listToggle(e.name, list), def)
		if e.kind == KindEgress && e.name == "anthropic" && inList("anthropic", list) {
			return []string{"  note: Claude Code does not start without anthropic"}
		}
		return nil
	}
	s := e.setting
	switch s.Kind {
	case FlagOn:
		// On again, and the file does not set it: no change (on is the
		// default).
		switch {
		case m.get(s.Key, "1") != "0":
			m.record(s.Key, "set 0")
		case m.fileValue(s.Key) == "unset":
			m.record(s.Key, "unset")
		default:
			m.record(s.Key, "set 1")
		}
	case Flag:
		if m.get(s.Key, "") == "1" {
			m.record(s.Key, "unset")
		} else {
			m.record(s.Key, "set 1")
		}
	default:
		m.focus = &question{key: s.Key, text: s.Text}
	}
	return nil
}

// index gives the index of the entry with the number n: decimal digits,
// also with zeros first.
func (m *Model) index(n string) (int, bool) {
	if n == "" || strings.Trim(n, "0123456789") != "" {
		return 0, false
	}
	t := strings.TrimLeft(n, "0")
	if len(t) > 9 {
		return 0, false
	}
	num, err := strconv.Atoi("0" + t)
	if err != nil {
		return 0, false
	}
	i := num - m.first
	if i < 0 || i >= len(m.entries) {
		return 0, false
	}
	return i, true
}

// Prompt gives the text of the question that has the focus. It is empty
// when the focus is on the menu.
func (m *Model) Prompt() string {
	if m.focus == nil {
		return ""
	}
	return "  " + m.focus.key + " (" + m.focus.text + ") [" + m.get(m.focus.key, "") + "]; Enter keeps it, - unsets: "
}

// Answer gives the reply to the question that has the focus. A value that
// a check refuses gives the reason, and the question keeps the focus.
// Else the focus goes back to the menu. Spaces at the start and at the
// end go. An empty reply keeps the value. "-" unsets the key.
func (m *Model) Answer(reply string) []string {
	if m.focus == nil {
		return nil
	}
	key := m.focus.key
	reply = trimSpace(reply)
	var why string
	switch {
	case reply == "":
	case reply == "-":
		m.record(key, "unset")
	default:
		why = checkValue(key, reply)
		if why == "" {
			m.record(key, "set "+reply)
		}
	}
	if why != "" {
		return []string{"  " + why}
	}
	m.focus = nil
	return nil
}

// Cancel ends the question that has the focus with no change: the input
// ended.
func (m *Model) Cancel() {
	m.focus = nil
}

// checkValue gives the reason why config.toml cannot take the value of
// key, or an empty text.
func checkValue(key, v string) string {
	shown, notUTF8 := manifest.ShownForm(v)
	switch {
	case notUTF8:
		return "a value in UTF-8: this value has bytes that are not UTF-8"
	case shown != v:
		// config.toml refuses a terminal control character in a value
		// (internal/toml/termtext.go).
		return "a value without control characters"
	case key == "AB_UPDATE_EVERY" && !isSeconds(v):
		return "a number of seconds"
	case key == "AB_LLM_LOCAL_PORT" && !isPort(v):
		return "a port from 1024 to 65535"
	}
	return ""
}

// isSeconds: 0, or digits with no 0 first.
func isSeconds(v string) bool {
	return v == "0" || (v != "" && v[0] != '0' && strings.Trim(v, "0123456789") == "")
}

// isPort: 4 or 5 digits with no 0 first, from 1024 to 65535.
func isPort(v string) bool {
	if len(v) < 4 || len(v) > 5 || v[0] == '0' || strings.Trim(v, "0123456789") != "" {
		return false
	}
	p, _ := strconv.Atoi(v)
	return p >= 1024 && p <= 65535
}

// inList is true when the list (words with one space between them) has the
// word.
func inList(word, list string) bool {
	return strings.Contains(" "+list+" ", " "+word+" ")
}

// listToggle gives the list with word added at the end, or with each word
// that is the same removed.
func listToggle(word, list string) string {
	var out string
	if inList(word, list) {
		for _, w := range strings.Fields(list) {
			if w != word {
				out += w + " "
			}
		}
	} else {
		out = list + " " + word
	}
	out = strings.TrimPrefix(out, " ")
	return strings.TrimSuffix(out, " ")
}

// sameSet is true when the two lists have the same items, in any order.
// Commas and spaces split the items.
func sameSet(a, b string) bool {
	items := func(s string) []string {
		f := strings.FieldsFunc(s, func(r rune) bool { return r == ',' || r == ' ' })
		slices.Sort(f)
		return slices.Compact(f)
	}
	return slices.Equal(items(a), items(b))
}
