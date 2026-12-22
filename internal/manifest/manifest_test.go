package manifest

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"testing/fstest"
)

var schemaDir = filepath.Join("..", "..", "lib", "toml-schema")

func load(t *testing.T, fsys fstest.MapFS, origin Origin) *Module {
	t.Helper()
	m, err := Load(fsys, Source{Name: "tracker", Origin: origin, Dir: "/m/tracker", SchemaDir: schemaDir})
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func file(s string) *fstest.MapFile { return &fstest.MapFile{Data: []byte(s), Mode: 0o644} }

const server = "[[servers]]\nname = \"tracker\"\nurl = \"https://mcp.tracker.example/mcp\"\n"

// The tree id is the id that git gives to the same files: the owner x bit
// and the sort order of git, where a directory sorts as its name with a
// "/" at its end.
func TestTreeIsTheTreeOfGit(t *testing.T) {
	git, err := exec.LookPath("git")
	if err != nil {
		t.Skip("no git")
	}
	dir := t.TempDir()
	files := map[string]os.FileMode{
		"module.toml": 0o644, "foo.txt": 0o644, "foo-bar": 0o755, "foo0": 0o744,
		"foo/a": 0o654, "foo/b/c": 0o700, "mcp.sh": 0o755,
	}
	for name, mode := range files {
		p := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		data := "x " + name + "\n"
		if name == "module.toml" {
			data = "format = 1\n" + server
		}
		if err := os.WriteFile(p, []byte(data), mode); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(p, mode); err != nil {
			t.Fatal(err)
		}
	}
	run := func(args ...string) string {
		cmd := exec.Command(git, args...)
		cmd.Dir = dir
		cmd.Env = append(os.Environ(), "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1")
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	run("init", "--quiet", "--object-format=sha1")
	run("-c", "core.fileMode=true", "add", "-A", ".")
	want := run("write-tree")
	if err := os.RemoveAll(filepath.Join(dir, ".git")); err != nil {
		t.Fatal(err)
	}
	m, err := Load(os.DirFS(dir), Source{Name: "tracker", Origin: Git, Dir: dir, SchemaDir: schemaDir})
	if err != nil {
		t.Fatal(err)
	}
	if m.Tree() != want {
		t.Fatalf("tree %s, git gives %s", m.Tree(), want)
	}
	if !m.IsScript() {
		t.Fatal("a Module of format 1 with an mcp.sh is not a Script module")
	}
}

// An empty directory is a tree too, as git mktree makes it.
func TestTreeOfAnEmptyDirectory(t *testing.T) {
	m := load(t, fstest.MapFS{"module.toml": file("format = 1\n" + server), "d": {Mode: os.ModeDir | 0o755}}, Local)
	// The tree with module.toml and the empty tree d (4b825dc...).
	sub, _ := hex.DecodeString("4b825dc642cb6eb9a060e54bf8d69288fbee4904")
	blob := object("blob", []byte("format = 1\n"+server))
	body := append([]byte("40000 d\x00"), sub...)
	body = append(append(body, "100644 module.toml\x00"...), blob...)
	if want := hex.EncodeToString(object("tree", body)); m.Tree() != want {
		t.Fatalf("tree %s, want %s", m.Tree(), want)
	}
}

func TestLinkIsBroken(t *testing.T) {
	m := load(t, fstest.MapFS{
		"module.toml": file("format = 1\n" + server),
		"sub/x":       {Data: []byte("module.toml"), Mode: os.ModeSymlink | 0o777},
	}, Local)
	ps := m.Problems()
	if len(ps) != 1 || ps[0].Code != "not-a-file" || ps[0].Kind != Broken || ps[0].Effect != Keep ||
		ps[0].Key != "" || ps[0].File != "/m/tracker/sub/x" {
		t.Fatalf("problems %+v, want one not-a-file for sub/x", ps)
	}
	if m.Tree() != "" {
		t.Fatalf("tree %q with a link", m.Tree())
	}
}

func TestModuleFacts(t *testing.T) {
	text := "format = 1\n" + server
	m := load(t, fstest.MapFS{"module.toml": file(text)}, Local)
	sum := sha256.Sum256([]byte(text))
	if m.ManifestSHA() != hex.EncodeToString(sum[:]) {
		t.Errorf("ManifestSHA %s", m.ManifestSHA())
	}
	if m.IsScript() || m.Declared().Code {
		t.Error("a Module with no mcp.sh has code")
	}
	if m.OwnerKey() != "tracker" || m.Name() != "tracker" {
		t.Errorf("OwnerKey %q, Name %q", m.OwnerKey(), m.Name())
	}
	g := load(t, fstest.MapFS{"module.toml": file(text)}, Git)
	if g.OwnerKey() != "git:tracker" || !g.GitRules() {
		t.Errorf("Module from git: OwnerKey %q, GitRules %v", g.OwnerKey(), g.GitRules())
	}
}

// Format 1 is read as a part of format 2. Only a shared Module can have
// format 2 now, and format 2 has no own_secrets.
func TestFormat2(t *testing.T) {
	two := "format = 2\ndescription = \"d\"\n" + server
	m := load(t, fstest.MapFS{"module.toml": file(two)}, Shared)
	if len(m.Problems()) != 0 {
		t.Fatalf("shared format 2: %+v", m.Problems())
	}
	v := New(Deps{Host: OSHost{}}).View(context.Background(), m, nil, Where{})
	if v.Status() != 0 || len(v.Servers) != 1 || v.Servers[0].Description != "d" {
		t.Fatalf("shared format 2: view %+v", v)
	}
	if m.IsScript() {
		t.Error("format 2 is a Script module")
	}

	m = load(t, fstest.MapFS{"module.toml": file("format = 2\nown_secrets = [\"key\"]\n" + server)}, Shared)
	want := "/m/tracker/module.toml:2: unknown key 'own_secrets': format 2 has no own_secrets; use generate = true in the table of the secret (unknown-key)"
	if ps := m.Problems(); len(ps) != 1 || ps[0].Text != want || ps[0].Line != 2 {
		t.Fatalf("own_secrets in format 2: %+v", ps)
	}

	for _, o := range []Origin{Local, Git} {
		m = load(t, fstest.MapFS{"module.toml": file(two)}, o)
		ps := m.Problems()
		if len(ps) != 1 || ps[0].Code != "newer-format" || ps[0].Line != 1 || !strings.Contains(ps[0].Text, "comes in a later agentbox release") {
			t.Fatalf("origin %d, format 2: %+v", o, ps)
		}
	}

	m = load(t, fstest.MapFS{"module.toml": file("format = 3\n" + server)}, Shared)
	if ps := m.Problems(); len(ps) != 1 || ps[0].Code != "newer-format" || !strings.Contains(ps[0].Text, "'format' is 3") {
		t.Fatalf("format 3: %+v", ps)
	}
}

// A status-1 problem and a later status-2 problem: the View has both, in
// their order, and the Broken problem wins (the golden case
// status-1-then-status-2).
func TestStatusOneThenTwo(t *testing.T) {
	m := load(t, fstest.MapFS{"module.toml": file(`format = 1

[settings.TRACKER_URL]
required = true
check = "url"

[settings.TRACKER_SITES]
list = true
check = "url"

[secrets."site_{item}"]
for_each = "TRACKER_SITES"

[[servers]]
name = "tracker"
url = "{TRACKER_URL.base}/mcp"
`)}, Local)
	v := New(Deps{Host: OSHost{}}).View(context.Background(), m,
		Settings{"TRACKER_SITES": {Text: "https://a.example", Place: "config.toml:1"}}, Where{ConfigFile: "config.toml"})
	ps := v.Problems
	if len(ps) != 2 || ps[0].Code != "missing-setting" || ps[0].Effect != TakeAway || ps[1].Code != "bad-secret-name" || ps[1].Effect != Keep {
		t.Fatalf("problems %+v", ps)
	}
	if v.Status() != 2 || v.Message() != ps[1].Text {
		t.Fatalf("status %d, message %q", v.Status(), v.Message())
	}
}

func TestShownText(t *testing.T) {
	for in, want := range map[string]string{
		"a\x1bb":                `a\x1bb`,
		"a\u202eb":              "a<U+202E>b",
		"a\xffb":                `a\xffb`,
		"\uFFFD":                "\uFFFD",
		strings.Repeat("é", 41): strings.Repeat("é", 40) + "...",
	} {
		if got := shownText(in); got != want {
			t.Errorf("shownText(%q) = %q, want %q", in, got, want)
		}
	}
	if _, bad := shownForm("a\xffb"); !bad {
		t.Error("shownForm: no mark for a byte that is not UTF-8")
	}
}

func TestTokens(t *testing.T) {
	var got []string
	for _, tok := range tokens("a{{b}}{c}{d{e}f}g{}") {
		got = append(got, tok.text)
	}
	want := []string{"a", "{{", "b", "}}", "{c}", "{", "d", "{e}", "f", "}", "g", "{}"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("tokens %q, want %q", got, want)
	}
}

// writeModule makes a Module with a good module.toml in a new directory.
func writeModule(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "module.toml"), []byte("format = 1\n"+server), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func loadDir(t *testing.T, dir string) *Module {
	t.Helper()
	m, err := Load(os.DirFS(dir), Source{Name: "tracker", Origin: Local, Dir: dir, SchemaDir: schemaDir})
	if err != nil {
		t.Fatalf("Load gives an error, not a problem: %v", err)
	}
	return m
}

// A name that is not UTF-8 gives a Broken problem, not an error: io/fs
// cannot open it.
func TestNameNotUTF8IsBroken(t *testing.T) {
	dir := writeModule(t)
	if err := os.WriteFile(filepath.Join(dir, "n\xff"), []byte("x"), 0o644); err != nil {
		t.Skipf("the file system refuses the name: %v", err)
	}
	ps := loadDir(t, dir).Problems()
	if len(ps) != 1 || ps[0].Code != "bad-file-name" || ps[0].File != filepath.Join(dir, "n\xff") {
		t.Fatalf("problems %+v, want one bad-file-name", ps)
	}
	// The text has the shown form of the name, File has the raw name.
	if !strings.Contains(ps[0].Text, `/n\xff:`) || strings.Contains(ps[0].Text, "\xff") {
		t.Fatalf("text %q, want the shown form n\\xff", ps[0].Text)
	}
}

// A file or a directory that agentbox cannot read gives a Broken problem,
// not an error.
func TestUnreadableIsBroken(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read each file")
	}
	// A file of mode 0, a directory of mode 0, and a directory of mode
	// 0644: it gives its names (r), but not the facts of its files (no x).
	for _, c := range []struct {
		name string
		mode os.FileMode
		bad  string // the entry of the problem
	}{
		{"secret", 0, "secret"},
		{"d", 0, "d"},
		{"d", 0o644, "d/f"},
	} {
		dir := writeModule(t)
		p := filepath.Join(dir, c.name)
		if c.name == "d" {
			if err := os.Mkdir(p, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(p, "f"), []byte("x"), 0o644); err != nil {
				t.Fatal(err)
			}
		} else if err := os.WriteFile(p, []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(p, c.mode); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { os.Chmod(p, 0o755) })
		ps := loadDir(t, dir).Problems()
		if len(ps) != 1 || ps[0].Code != "unreadable" || ps[0].File != filepath.Join(dir, c.bad) {
			t.Fatalf("%s, mode %o: problems %+v, want one unreadable for %s", c.name, c.mode, ps, c.bad)
		}
	}
}

// A Load with no module.toml is a fault of the caller: an error.
func TestNoManifestIsAnError(t *testing.T) {
	if _, err := Load(fstest.MapFS{"x": file("x")}, Source{Name: "tracker", SchemaDir: schemaDir}); err == nil {
		t.Fatal("no error for a directory with no module.toml")
	}
}

// fakeHost gives fixed answers for the Check file.
type fakeHost struct {
	mode     fs.FileMode
	readable bool
}

func (h fakeHost) Stat(context.Context, string) (fs.FileInfo, error) {
	return fstest.MapFS{"f": {Mode: h.mode}}.Stat("f")
}
func (h fakeHost) Readable(context.Context, string) bool { return h.readable }
func (h fakeHost) Resolve(_ context.Context, p string) (string, error) {
	return p, nil
}
func (h fakeHost) LookPath(context.Context, []string, string) (string, error) {
	return "", fs.ErrNotExist
}

// The Check file needs a regular file that agentbox can read, as
// [[ -f && -r ]] of bash.
func TestCheckFile(t *testing.T) {
	for _, c := range []struct {
		h  fakeHost
		ok bool
	}{
		{fakeHost{0o644, true}, true},
		{fakeHost{0o644, false}, false},
		{fakeHost{fs.ModeDir | 0o755, true}, false},
		{fakeHost{fs.ModeNamedPipe | 0o644, true}, false},
	} {
		if why := checkFile(context.Background(), c.h, Where{}, "/x"); (why == "") != c.ok {
			t.Errorf("host %+v: reason %q, want ok %v", c.h, why, c.ok)
		}
	}
}

// lowercase = true changes only the ASCII letters, as bash in the C
// locale. bash in a UTF-8 locale also changes other letters; the spec
// accepts this difference.
func TestLowercaseIsASCIIOnly(t *testing.T) {
	m := load(t, fstest.MapFS{"module.toml": file("format = 1\n[settings.T]\nlowercase = true\n" + server)}, Local)
	v := New(Deps{Host: OSHost{}}).View(context.Background(), m, Settings{"T": {Text: "ÄBC\u212A"}}, Where{})
	if got := v.Settings[0].Value; got != "Äbc\u212A" {
		t.Fatalf("value %q, want %q", got, "Äbc\u212A")
	}
}

func TestReserved(t *testing.T) {
	m := load(t, fstest.MapFS{"module.toml": file("format = 1\n" + server)}, Local)
	g := load(t, fstest.MapFS{"module.toml": file("format = 1\n" + server)}, Git)
	for _, c := range []struct {
		m    *Module
		key  string
		want bool
	}{
		{m, "TZ", true}, {m, "AB_X", true}, {m, "TRACKER_URL", false},
		{m, "GITMOD_TRACKER__URL", true}, {g, "GITMOD_TRACKER__URL", false},
		{g, "GITMOD_TRACKER__", true}, {g, "GITMOD_OTHER__URL", true},
	} {
		if got := c.m.Reserved(c.key); got != c.want {
			t.Errorf("git rules %v, %s: reserved %v, want %v", c.m.GitRules(), c.key, got, c.want)
		}
	}
}

// bashList gives the items of the bash array name in file, with no
// quotes and no comments.
func bashList(t *testing.T, file, name string) []string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "lib", file))
	if err != nil {
		t.Fatal(err)
	}
	_, rest, ok := strings.Cut(string(data), "\n"+name+"=(\n")
	body, _, ok2 := strings.Cut(rest, "\n)")
	if !ok || !ok2 {
		t.Fatalf("no array %s in %s", name, file)
	}
	var out []string
	for _, line := range strings.Split(body, "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "#") {
			continue
		}
		for _, w := range strings.Fields(line) {
			out = append(out, strings.Trim(w, "'"))
		}
	}
	return out
}

// The list of reserved names is a copy of the bash list.
func TestReservedListsAreTheListsOfBash(t *testing.T) {
	if got, want := strings.Join(reservedNames, " "), strings.Join(bashList(t, "config.sh", "RESERVED_NAMES"), " "); got != want {
		t.Errorf("reservedNames\n%s\nRESERVED_NAMES\n%s", got, want)
	}
}

// The fixed list of the short names that a Module with git rules cannot
// have (story 42). It does not grow after v0.4.0: a change of
// reservedShort fails here. Each item is also a reserved name. Each glob
// refuses a probe name, and a name outside the list passes.
func TestReservedShortNamesFrozen(t *testing.T) {
	frozen := []string{
		"AB_*", "MCP_*", "GITMOD_*", "BASH*", "GIT_*", "LD_*", "XDG_*", "LC_*",
		"HOME", "PATH", "IFS", "PWD", "OLDPWD", "SHELL", "USER", "LOGNAME", "TERM", "TZ", "LANG", "TMPDIR",
		"CDPATH", "CHILD_MAX", "COLUMNS", "COMPREPLY", "COMP_*", "COPROC", "DIRSTACK", "EMACS", "ENV", "EPOCHREALTIME", "EPOCHSECONDS", "EUID",
		"EXECIGNORE", "FCEDIT", "FIGNORE", "FUNCNAME", "FUNCNEST", "GLOBIGNORE", "GLOBSORT", "GROUPS", "HISTCMD", "HISTCONTROL", "HISTFILE",
		"HISTFILESIZE", "HISTIGNORE", "HISTSIZE", "HISTTIMEFORMAT", "HOSTFILE", "HOSTNAME", "HOSTTYPE", "IGNOREEOF", "INPUTRC",
		"INSIDE_EMACS", "LINENO", "LINES", "MACHTYPE", "MAIL", "MAILCHECK", "MAILPATH", "MAPFILE", "OPTARG", "OPTERR", "OPTIND", "OSTYPE",
		"PIPESTATUS", "POSIXLY_CORRECT", "PPID", "PROMPT_COMMAND", "PROMPT_DIRTRIM", "PS0", "PS1", "PS2", "PS3", "PS4", "RANDOM", "READLINE_*",
		"REPLY", "SECONDS", "SHELLOPTS", "SHLVL", "SRANDOM", "TIMEFORMAT", "TMOUT", "UID",
		"TEXTDOMAIN", "TEXTDOMAINDIR", "COPROC_*",
	}
	if got, want := strings.Join(reservedShort, " "), strings.Join(frozen, " "); got != want {
		t.Errorf("reservedShort\n%s\nwant\n%s", got, want)
	}
	for _, g := range reservedShort {
		if !slices.Contains(reservedNames, g) {
			t.Errorf("not in reservedNames: %s", g)
		}
	}
	for _, c := range []struct {
		name string
		code string
	}{
		{"AB_X", "reserved-short-name"}, {"MCP_X", "reserved-short-name"}, {"GITMOD_X", "reserved-short-name"},
		{"BASHX", "reserved-short-name"}, {"GIT_X", "reserved-short-name"}, {"LD_X", "reserved-short-name"},
		{"XDG_X", "reserved-short-name"}, {"LC_X", "reserved-short-name"}, {"COMP_X", "reserved-short-name"},
		{"READLINE_X", "reserved-short-name"}, {"COPROC_X", "reserved-short-name"}, {"URL", ""}, {"LANGUAGE", ""},
	} {
		m := load(t, fstest.MapFS{"module.toml": file("format = 1\n[settings." + c.name + "]\n" + server)}, Git)
		code := ""
		if ps := m.Problems(); len(ps) > 0 {
			code = ps[0].Code
		}
		if code != c.code {
			t.Errorf("%s: problem %q, want %q", c.name, code, c.code)
		}
	}
}

// A FIFO in a real directory is not a file: not-a-file, as a link.
func TestFIFOIsBroken(t *testing.T) {
	dir := writeModule(t)
	p := filepath.Join(dir, "pipe")
	if err := syscall.Mkfifo(p, 0o644); err != nil {
		t.Skipf("mkfifo: %v", err)
	}
	ps := loadDir(t, dir).Problems()
	if len(ps) != 1 || ps[0].Code != "not-a-file" || ps[0].File != p {
		t.Fatalf("problems %+v, want one not-a-file", ps)
	}
}

// A name with a terminal control character: the text has its shown form,
// File has the raw name.
func TestBadEntryTextIsShown(t *testing.T) {
	dir := writeModule(t)
	name := "a\x1b]0;x\x07"
	if err := os.Symlink("module.toml", filepath.Join(dir, name)); err != nil {
		t.Fatal(err)
	}
	ps := loadDir(t, dir).Problems()
	if len(ps) != 1 || ps[0].File != filepath.Join(dir, name) {
		t.Fatalf("problems %+v, want one for the link", ps)
	}
	if strings.ContainsAny(ps[0].Text, "\x1b\x07") || !strings.Contains(ps[0].Text, `a\x1b]0;x\x07:`) {
		t.Fatalf("text %q, want the shown form of the name", ps[0].Text)
	}
}

// Problems and Declared give copies: a change of them does not change
// the Module.
func TestCopiesOfTheModule(t *testing.T) {
	m := load(t, fstest.MapFS{"module.toml": file("format = 1\negress = [\"{U.host}\"]\nown_secrets = [\"k\"]\n" +
		"[settings.U]\ncheck = \"url\"\n[secrets.s]\n[images]\napp = \"x:1\"\n" + server)}, Local)
	d := m.Declared()
	d.Servers[0].Name = "changed"
	d.Egress[0].Host = "changed"
	d.Egress[0].From[0] = "changed"
	d.Secrets[0] = "changed"
	d.OwnSecrets[0] = "changed"
	d.Images[0].Ref = "changed"
	again := m.Declared()
	if again.Servers[0].Name != "tracker" || again.Egress[0].Host != "{U.host}" || again.Egress[0].From[0] != "U" ||
		again.Secrets[0] != "tracker_s" || again.OwnSecrets[0] != "tracker_k" || again.Images[0].Ref != "x:1" {
		t.Fatalf("a change of Declared changed the Module: %+v", again)
	}
	b := load(t, fstest.MapFS{"module.toml": file("format = 0\n" + server)}, Local)
	b.Problems()[0].Code = "changed"
	if b.Problems()[0].Code != "bad-format" {
		t.Fatal("a change of Problems changed the Module")
	}
	v := New(Deps{}).View(context.Background(), b, nil, Where{})
	v.Problems[0].Code = "changed"
	if b.Problems()[0].Code != "bad-format" {
		t.Fatal("a change of the View changed the Module")
	}
}
