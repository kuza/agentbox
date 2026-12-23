package manifest

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"
	"testing/fstest"
	"unsafe"

	gotoml "github.com/pelletier/go-toml/v2"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/toml"
)

// full uses each key of format 2. The cases of TestFormat2Rules change one
// part of it.
const full = `format = 2
description = "d"

[settings.URL]
check = "url"
default = "https://t.example/api/mcp/"
[settings.TEAMS]
list = true
check = "name"
not_empty = true
default = "red blue"
[settings.LEVEL]
regex = "[a-z]+"
default = "info"
[settings.LIMIT]
range = [1, 20]
default = "5"
[settings.PORT]
check = "port"
range = [1024, 65535]
default = "8600"
[settings.CMD]
check = "command"
default = "tool --x"
[settings.CA]
check = "file"
[settings.PIN]
help = "h"
[settings.PLAIN]

[secrets.tok]
base64 = "u:{value}"
[secrets.key]
generate = true
[secrets.made]
hook = true
[secrets."pat_{item}"]
for_each = "TEAMS"

[images]
app = "docker.io/x/app:1.2"
[image_pins]
app = "PIN"
[builds.loc]
image = "localhost/agentbox-tracker-x"
containerfile = "img/Containerfile"
context = "img/ctx"
inputs = ["img/version"]
help = "run make"

[values.api]
url = "URL"
trim_suffix = [{ suffix = "/", repeat = true }, { suffix = "/mcp" }]
[values.mode]
text = "plain"
else = "tls"
when = { setting = "URL", scheme = "http" }

[[networks]]
name = "ab-mcp-tracker-in"
internal = true

[[host_access]]
name = "ca"
kind = "file"
setting = "CA"
optional = true
private = true
[[host_access]]
name = "conf"
kind = "file"
file = "conf/t.toml"
optional = true

[hook]
image = "app"
program = "hook/run"
steps = ["check", "start", "secret_value"]
files = ["ca"]
take_away_on_failure = true
[[hook.slots]]
name = "out"

[[sidecars]]
name = "ab-mcp-tracker-srv"
image = "app"
networks = ["ab-mcp-tracker-in"]
dns = ["127.0.0.1"]
env = { A = "{api}", B = "{mode}" }
secret_env = { "PAT_{index}" = "pat_{item}", T = "tok" }
secret_files = { key = "/run/key" }
args = ["--level", "{LEVEL}"]
[[sidecars]]
name = "ab-mcp-tracker"
image = "nginx"
networks = ["ab-internal", "ab-mcp-tracker-in"]
upstream = "ab-mcp-tracker-srv"
files = [
  { file = "a.conf", path = "/etc/a.conf" },
  { template = "b.conf", path = "/etc/b.conf" },
  { host_file = "ca", path = "/etc/ca.pem", when = { setting = "CA", set = true } },
  { slot = "out", path = "/etc/out" },
]

[[warnings]]
text = "no TLS at {URL.host}"
when = { setting = "URL", scheme = "http" }

[[servers]]
name = "tracker"
url = "http://ab-mcp-tracker:8080/mcp"
caller = true
`

const digest = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

func fullFiles() fstest.MapFS {
	return fstest.MapFS{
		"hook/run": file("#!/bin/sh\n"), "a.conf": file("a {x}\n"), ".hidden": file(""),
		"b.conf":            file("top\n# --- for_each TEAMS ---\nt{index} {item} {{x}\n# --- end for_each ---\nend\n"),
		"img/Containerfile": file("FROM x\n"), "img/version": file("v1\n\n"), "img/ctx/f": file("f"),
	}
}

func open2(t *testing.T, fsys fstest.MapFS, origin Origin) *Module {
	t.Helper()
	m, err := loadSource(fsys, Source{Name: "tracker", Origin: origin, Dir: "/m/tracker", SchemaDir: schemaDir}, true)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// TestFormat2Rules changes one part of a Manifest. An empty code tells
// that Load accepts the Manifest: each rule has both sides, because the
// Manifest full obeys each one.
func TestFormat2Rules(t *testing.T) {
	const program = "[[host_access]]\nname = \"prog\"\nkind = \"program\"\nsetting = \"CMD\"\nport = \"PORT\"\nargs = [\"--mcp\"]\n[hook]\n"
	const imgs = `app = "docker.io/x/app:1.2"`
	const a = `{ file = "a.conf", path = "/etc/a.conf" }`
	cases := []struct {
		name, old, new, code string
	}{
		{"full", "", "", ""},

		{"regex", `"[a-z]+"`, `"[a-z"`, "bad-regex"},
		{"regex that closes the group", `"[a-z]+"`, `"a)(b"`, "bad-regex"},
		{"regex empty", `"[a-z]+"`, `""`, "bad-regex"},
		{"regex alternatives", `"[a-z]+"`, `"info|debug"`, ""},
		{"range one number", "[1, 20]", "[1]", "bad-range"},
		{"range order", "[1, 20]", "[20, 1]", "bad-range"},
		{"range text", "[1, 20]", `["a", "b"]`, "bad-name"},
		{"not_empty of one value", "[settings.PLAIN]", "[settings.PLAIN]\nnot_empty = true", "bad-setting"},
		{"command list", "[settings.CMD]", "[settings.CMD]\nlist = true", "bad-setting"},
		{"unknown check", `check = "command"`, `check = "shell"`, "unknown-check"},

		{"base64 no value", `"u:{value}"`, `"u:"`, "bad-secret"},
		{"base64 two values", `"u:{value}"`, `"{value}{value}"`, "bad-secret"},
		{"base64 another name", `"u:{value}"`, `"{value}{URL}"`, "bad-secret"},
		{"base64 braces", `"u:{value}"`, `"{{{value}}}"`, ""},
		{"two makers", "generate = true", "generate = true\nbase64 = \"{value}\"", "bad-secret"},
		{"generate for_each", "for_each = \"TEAMS\"\n\n", "for_each = \"TEAMS\"\ngenerate = true\n\n", "bad-secret"},

		{"image", imgs, `app = "docker.io/X Y"`, "bad-image"},
		{"image name of the core", imgs, imgs + "\nnginx = \"docker.io/x/y\"", "reserved-image"},
		{"build name of the core", "[builds.loc]", "[builds.agentbox]", "reserved-image"},
		{"image with the name agentbox", imgs, imgs + "\nagentbox = \"docker.io/x/y\"", "reserved-image"},
		{"build two times", "[values.api]", "[builds.b]\nimage = \"localhost/agentbox-tracker-x\"\ncontainerfile = \"img/Containerfile\"\ncontext = \"img/ctx\"\n[values.api]", "duplicate-image"},
		{"build and image", "[builds.loc]", "[builds.app]", "duplicate-image"},
		{"build of another module", "agentbox-tracker-x", "agentbox-other", "bad-image"},
		{"build containerfile", `"img/Containerfile"`, `"img/none"`, "missing-file"},
		{"build containerfile outside", `"img/Containerfile"`, `"../Containerfile"`, "bad-path"},
		{"build context", `"img/ctx"`, `"img/none"`, "missing-file"},
		{"build context outside", `"img/ctx"`, `"/etc"`, "bad-path"},
		{"build input", `"img/version"`, `"img/none"`, "missing-file"},
		{"pin of no image", "app = \"PIN\"", "none = \"PIN\"", "bad-image-pin"},
		{"pin with no setting", "app = \"PIN\"", "app = \"NONE\"", "bad-image-pin"},
		{"pin with a default", "help = \"h\"", "default = \"docker.io/x/y\"", "bad-image-pin"},

		{"pin with the default 0", "help = \"h\"", "default = \"0\"", "bad-image-pin"},
		{"pin with the default false", "help = \"h\"", "default = false", "bad-image-pin"},
		{"pin with the regex 0", "help = \"h\"", "regex = \"0\"", "bad-image-pin"},
		{"pin with required", "help = \"h\"", "required = true", "bad-image-pin"},
		{"pin with required = false", "help = \"h\"", "required = false", ""},

		{"value suffix with a slash at its end", `suffix = "/mcp"`, `suffix = "/mcp/"`, "bad-value-table"},
		{"value suffix of two slashes", `suffix = "/mcp"`, `suffix = "//"`, "bad-value-table"},
		{"value url", `url = "URL"`, `url = "LEVEL"`, "bad-value-table"},
		{"value suffix", `suffix = "/mcp"`, `suffix = "mcp"`, "bad-value-table"},
		{"value both kinds", `text = "plain"`, "text = \"plain\"\nurl = \"URL\"", "bad-value-table"},
		{"value no else", "else = \"tls\"\n", "", "bad-value-table"},
		{"value text with a space", `text = "plain"`, `text = "a b"`, "bad-value-table"},
		{"value text with a |", `else = "tls"`, `else = "a|b"`, "bad-value-table"},
		{"value reserved", "[values.mode]", "[values.module]", "bad-value-table"},
		{"value of a value", `text = "plain"`, `text = "{api}"`, "bad-substitution"},
		{"value in a server", "tracker:8080/mcp", "tracker:8080/{mode}", "bad-substitution"},
		{"condition setting", `{ setting = "CA", set = true }`, `{ setting = "NONE", set = true }`, "bad-condition"},
		{"condition both", `{ setting = "CA", set = true }`, `{ setting = "URL", set = true, scheme = "http" }`, "bad-condition"},
		{"condition none", `{ setting = "CA", set = true }`, `{ setting = "CA" }`, "bad-condition"},
		{"condition no url", `{ setting = "CA", set = true }`, `{ setting = "CA", scheme = "http" }`, "bad-condition"},
		{"condition scheme", `{ setting = "CA", set = true }`, `{ setting = "URL", scheme = "ftp" }`, "bad-condition"},
		{"condition not set", `{ setting = "CA", set = true }`, `{ setting = "CA", set = false }`, ""},

		{"network name", `name = "ab-mcp-tracker-in"`, `name = "ab-mcp-other"`, "bad-network"},
		{"network with a way out", "internal = true", "internal = false", "bad-network"},
		{"network two times", "[[host_access]]\nname = \"ca\"", "[[networks]]\nname = \"ab-mcp-tracker-in\"\ninternal = true\n[[host_access]]\nname = \"ca\"", "duplicate-network"},
		{"sidecar network", `["ab-internal", "ab-mcp-tracker-in"]`, `["ab-services"]`, "unknown-network"},
		{"sidecar network host", `["ab-internal", "ab-mcp-tracker-in"]`, `["host"]`, "unknown-network"},
		{"sidecar no network", `["ab-internal", "ab-mcp-tracker-in"]`, `[]`, "unknown-network"},
		{"sidecar network two times", `["ab-internal", "ab-mcp-tracker-in"]`, `["ab-internal", "ab-internal"]`, "duplicate-network"},
		{"sidecar egress", `["ab-internal", "ab-mcp-tracker-in"]`, `["ab-internal", "ab-egress"]`, ""},

		{"host access name", `name = "conf"`, `name = "C"`, "bad-host-access"},
		{"host access two times", `name = "conf"`, `name = "ca"`, "bad-host-access"},
		{"host access setting", `setting = "CA"` + "\noptional", `setting = "NONE"` + "\noptional", "bad-host-access"},
		{"host file check", `setting = "CA"` + "\noptional", `setting = "LEVEL"` + "\noptional", "bad-host-access"},
		{"host file both", "file = \"conf/t.toml\"", "file = \"conf/t.toml\"\nsetting = \"CA\"", "bad-host-access"},
		{"host file port", "file = \"conf/t.toml\"", "file = \"conf/t.toml\"\nport = \"PORT\"", "bad-host-access"},
		{"optional host file with a default", "check = \"file\"", "check = \"file\"\ndefault = \"ca.pem\"", "bad-host-access"},
		{"optional host file with the default 0", "check = \"file\"", "check = \"file\"\ndefault = 0", "bad-host-access"},
		{"optional host file with a list as default", "check = \"file\"", "check = \"file\"\ndefault = [\"a\"]", "bad-host-access"},
		{"host file above", "conf/t.toml", "../t.toml", "bad-path"},
		{"host file tilde", "conf/t.toml", "~/t.toml", "bad-path"},
		{"host file absolute", "conf/t.toml", "/etc/t.toml", ""},
		{"host access kind", "kind = \"file\"\nfile", "kind = \"relay\"\nfile", "unknown-kind"},
		{"host program and its sidecar", "[hook]\n", program, "duplicate-sidecar"},

		{"hook image", `image = "app"` + "\nprogram", `image = "nginx"` + "\nprogram", "bad-hook"},
		{"hook agentbox image", `image = "app"` + "\nprogram", `image = "agentbox"` + "\nprogram", ""},
		{"hook program", `"hook/run"`, `"hook/none"`, "missing-file"},
		{"hook step", `"check", "start"`, `"stop", "start"`, "bad-hook"},
		{"hook step two times", `"check", "start"`, `"start", "start"`, "bad-hook"},
		{"hook no step", `["check", "start", "secret_value"]`, "[]", "bad-hook"},
		{"hook take away without start", "steps = [\"check\", \"start\", \"secret_value\"]\nfiles = [\"ca\"]\ntake_away_on_failure = true\n[[hook.slots]]\nname = \"out\"", "steps = [\"check\", \"secret_value\"]\ntake_away_on_failure = true", "bad-hook"},
		{"hook secret step", `"start", "secret_value"`, `"start"`, "bad-hook"},
		{"hook secret", "hook = true", "", "bad-hook"},
		{"hook file", `files = ["ca"]`, `files = ["none"]`, "bad-hook"},
		{"hook slot name", `name = "out"`, `name = "../x"`, "bad-hook"},
		{"hook slot two times", `name = "out"`, "name = \"out\"\n[[hook.slots]]\nname = \"out\"", "bad-hook"},
		{"hook slot without start", `"check", "start", `, `"check", `, "bad-hook"},

		{"sidecar name", `name = "ab-mcp-tracker-srv"`, `name = "ab-mcp-other"`, "bad-sidecar"},
		{"sidecar name of a longer module", `name = "ab-mcp-tracker-srv"`, `name = "ab-mcp-trackers"`, "bad-sidecar"},
		{"sidecar name with a space", `name = "ab-mcp-tracker-srv"`, `name = "ab-mcp-tracker-a b"`, "bad-sidecar"},
		{"sidecar name with a comma", `name = "ab-mcp-tracker-srv"`, `name = "ab-mcp-tracker-a,b"`, "bad-sidecar"},
		{"sidecar two times", `name = "ab-mcp-tracker"` + "\n", `name = "ab-mcp-tracker-srv"` + "\n", "duplicate-sidecar"},
		{"sidecar image", `image = "nginx"`, `image = "docker.io/x/y"`, "unknown-image"},
		{"sidecar agentbox image", `image = "nginx"`, `image = "agentbox"`, "unknown-image"},
		{"sidecar build", `image = "nginx"`, `image = "loc"`, ""},
		{"dns", "127.0.0.1", "resolver", "bad-dns"},
		{"dns zone", "127.0.0.1", "fe80::1%eth0", "bad-dns"},
		{"dns v6", "127.0.0.1", "::1", ""},
		{"upstream", `upstream = "ab-mcp-tracker-srv"`, `upstream = "ab-mcp-tracker"`, "bad-upstream"},
		{"env unknown setting", `A = "{api}"`, `A = "{NONE}"`, "bad-substitution"},
		{"env unchecked setting", `A = "{api}"`, `A = "{PLAIN}"`, "unchecked-setting"},
		{"env list setting", `A = "{api}"`, `A = "{TEAMS}"`, ""},
		{"env field of a list", `A = "{api}"`, `A = "{TEAMS.host}"`, "bad-substitution"},
		{"env item", `A = "{api}"`, `A = "{item}"`, "bad-substitution"},
		{"env field", `A = "{api}"`, `A = "{URL.base}{LIMIT}{LEVEL}{PORT}{module}"`, ""},
		{"arg unknown setting", `"{LEVEL}"]`, `"{NONE}"]`, "bad-substitution"},
		{"args text", `["--level", "{LEVEL}"]`, `[1]`, "type"},
		{"secret", `T = "tok"`, `T = "none"`, "unknown-secret"},
		{"secret for_each, no index", `"PAT_{index}"`, `"PAT"`, "bad-substitution"},
		{"secret index, no for_each", `T = "tok"`, `"T{index}" = "tok"`, "bad-substitution"},
		{"secret the caller token", `T = "tok"`, `T = "mcp_caller"`, ""},
		{"secret variable two times", `T = "tok"`, `A = "tok"`, "duplicate-env"},
		{"secret variable of an index", `T = "tok"`, `PAT_7 = "tok"`, "duplicate-env"},
		{"index and index, two names", `T = "tok"`, `"KEY_{index}" = "pat_{item}"`, ""},
		{"index and index, one name", `T = "tok"`, `"PAT_3{index}" = "pat_{item}"`, "duplicate-env"},
		{"index and index, one name with a suffix", `"PAT_{index}" = "pat_{item}"`, `"A3{index}" = "pat_{item}", "A{index}2" = "pat_{item}"`, "duplicate-env"},
		{"index and index, two suffixes", `"PAT_{index}" = "pat_{item}"`, `"A{index}_X" = "pat_{item}", "A{index}_Y" = "pat_{item}"`, ""},
		{"args control character", `"--level", `, `"--le\u001bvel", `, "control-character"},
		{"args new line", `"--level", `, `"--le\nvel", `, "control-character"},
		{"secret file for_each", `secret_files = { key`, `secret_files = { pat_x`, "unknown-secret"},
		{"secret file path", `"/run/key"`, `"/run/../key"`, "bad-path"},

		{"file two kinds", a, `{ file = "a.conf", slot = "out", path = "/etc/a.conf" }`, "bad-file"},
		{"file no kind", a, `{ path = "/etc/a.conf" }`, "bad-file"},
		{"file missing", a, `{ file = "none", path = "/etc/a.conf" }`, "missing-file"},
		{"file outside", a, `{ file = "../a.conf", path = "/etc/a.conf" }`, "bad-path"},
		{"file mount options", a, `{ file = "a.conf", path = "/etc/a.conf:rw" }`, "bad-path"},
		{"file and a secret file", "upstream = \"ab-mcp-tracker-srv\"\n", "secret_files = { key = \"/etc/a.conf\" }\n", "duplicate-path"},
		{"file two times", a, `{ file = "a.conf", path = "/etc/b.conf" }`, "duplicate-path"},
		{"file one copy name", a, a + `, { file = "a.conf", path = "/etc/c.conf" }`, "bad-file"},
		{"file hidden copy", a, `{ file = ".hidden", path = "/etc/h" }`, "bad-file"},
		{"file host file", `host_file = "ca"`, `host_file = "none"`, "bad-file"},
		{"file slot", `slot = "out"`, `slot = "none"`, "bad-file"},

		{"warning empty", `"no TLS at {URL.host}"`, `""`, "bad-warning"},
		{"warning setting", `{URL.host}`, `{NONE}`, "bad-substitution"},
		{"warning condition", `when = { setting = "URL", scheme = "http" }` + "\n\n[[servers]]", `when = { setting = "NONE", set = true }` + "\n\n[[servers]]", "bad-condition"},
	}
	seen := map[string]bool{}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if c.old != "" && !strings.Contains(full, c.old) {
				t.Fatalf("the Manifest has no %q", c.old)
			}
			fsys := fullFiles()
			fsys["module.toml"] = file(strings.Replace(full, c.old, c.new, 1))
			wantLoad(t, open2(t, fsys, Shared), c.code)
		})
		seen[c.code] = true
	}

	// A host program, in a Manifest of its own.
	const prog = `format = 2
[settings.CMD]
check = "command"
default = "tool"
[settings.PORT]
check = "port"
default = "8600"
[secrets.tok]
[[host_access]]
name = "prog"
kind = "program"
setting = "CMD"
port = "PORT"
args = ["--mcp", ""]
[[servers]]
name = "tracker"
url = "http://ab-mcp-tracker:8080/mcp"
caller = true
`
	const side = "[[sidecars]]\nname = \"ab-mcp-tracker-x\"\nimage = \"nginx\"\nnetworks = [\"ab-internal\"]\n"
	for _, c := range [][4]string{
		{"program", "", "", ""},
		{"program with no port", "port = \"PORT\"\n", "", "bad-host-access"},
		{"program with no command", "setting = \"CMD\"\n", "setting = \"PORT\"\n", "bad-host-access"},
		{"program with optional", "port = \"PORT\"\n", "port = \"PORT\"\noptional = true\n", "bad-host-access"},
		{"program with no caller", "caller = true\n", "", "bad-host-access"},
		{"program two times", "[[servers]]", "[[host_access]]\nname = \"b\"\nkind = \"program\"\nsetting = \"CMD\"\nport = \"PORT\"\n[[servers]]", "bad-host-access"},
		{"program and bridge_key", "[secrets.tok]", "[secrets.bridge_key]\ngenerate = true", "reserved-secret"},
		{"program and another sidecar", "[[servers]]", side + "[[servers]]", ""},
		{"program and the forwarder", "[[servers]]", strings.Replace(side, "-x", "-relay", 1) + "[[servers]]", "duplicate-sidecar"},
		{"the program as a mounted file", "[[servers]]", side + "files = [{ host_file = \"prog\", path = \"/x/y\" }]\n[[servers]]", "bad-file"},
		{"the program as a file of the hook", "[[servers]]", "[hook]\nimage = \"agentbox\"\nprogram = \"module.toml\"\nsteps = [\"check\"]\nfiles = [\"prog\"]\n[[servers]]", "bad-hook"},
		{"the bridge key in a sidecar", "[[servers]]", side + "secret_env = { K = \"bridge_key\" }\n[[servers]]", "unknown-secret"},
	} {
		t.Run(c[0], func(t *testing.T) {
			wantLoad(t, open2(t, fstest.MapFS{"module.toml": file(strings.Replace(prog, c[1], c[2], 1))}, Shared), c[3])
		})
		seen[c[3]] = true
	}

	// The marks of a file template.
	const block = "# --- for_each TEAMS ---\n{item}\n# --- end for_each ---\n"
	for _, c := range []struct {
		name, text string
		line       int
	}{
		{"template", block + "x\n" + block, 0},
		{"template with an indent", "a\n  # --- for_each TEAMS ---  \n{index}\n\t# --- end for_each ---", 0},
		{"template not a list", "\n# --- for_each LEVEL ---\n# --- end for_each ---\n", 2},
		{"template of a list with no check", "# --- for_each FREE ---\n# --- end for_each ---\n", 1},
		{"template in a block", "# --- for_each TEAMS ---\n" + block, 2},
		{"template with no end", "a\n# --- for_each TEAMS ---\n{item}\n", 2},
		{"template with no start", "a\nb\n# --- end for_each ---\n", 3},
		{"template with a bad mark", "# --- for_each TEAMS\n", 1},
		{"template item outside", "a\n{item}\n", 2},
	} {
		t.Run(c.name, func(t *testing.T) {
			fsys := fullFiles()
			fsys["module.toml"], fsys["b.conf"] = file(strings.Replace(full, "[settings.PLAIN]", "[settings.FREE]\nlist = true\n[settings.PLAIN]", 1)), file(c.text)
			m, code := open2(t, fsys, Shared), ""
			if c.line > 0 {
				code = "bad-template"
			}
			wantLoad(t, m, code)
			if c.line > 0 && (m.Problems()[0].Line != c.line || m.Problems()[0].File != "/m/tracker/b.conf") {
				t.Errorf("place %+v, want line %d of b.conf", m.Problems()[0], c.line)
			}
		})
	}
	seen["bad-template"] = true

	// Each code of format2.go has a case here or in TestFormat2GitRules.
	src, err := os.ReadFile("format2.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range regexp.MustCompile(`fault\("([a-z0-9-]+)"`).FindAllStringSubmatch(string(src), -1) {
		if !seen[c[1]] && !slices.Contains([]string{"image-not-pinned", "local-build", "code-in-format-2", "too-many-files"}, c[1]) {
			t.Errorf("no case for the code %s", c[1])
		}
	}
}

func wantLoad(t *testing.T, m *Module, code string) {
	t.Helper()
	ps := m.Problems()
	switch {
	case code == "" && len(ps) > 0:
		t.Errorf("Load refuses it: %+v", ps)
	case code != "" && (len(ps) != 1 || ps[0].Code != code || ps[0].Kind != Broken || ps[0].Effect != Keep || ps[0].Line == 0):
		t.Errorf("problems %+v, want one %s with a line", ps, code)
	}
}

// The git rules, for a Module from git and for a Module with rules = "git".
func TestFormat2GitRules(t *testing.T) {
	const base = `format = 2
[images]
app = "ghcr.io/x/app@` + digest + `"
[[sidecars]]
name = "ab-mcp-tracker"
image = "app"
networks = ["ab-internal"]
[[servers]]
url = "http://ab-mcp-tracker:8080/mcp"
`
	hook := func(image string) string {
		return "[hook]\nimage = \"" + image + "\"\nprogram = \"hook/run\"\nsteps = [\"check\"]\n[[servers]]"
	}
	for _, c := range [][4]string{
		{"digest", "", "", ""},
		{"tag", "app@" + digest, "app:1.2", "image-not-pinned"},
		{"tag and digest", "app@", "app:1.2@", "image-not-pinned"},
		{"no registry", "ghcr.io/x/app@", "x/app@", "image-not-pinned"},
		{"localhost", "ghcr.io/x/app@", "localhost/agentbox-tracker@", "image-not-pinned"},
		{"localhost with a port", "ghcr.io/x/app@", "localhost:5000/app@", "image-not-pinned"},
		{"localhost in upper case", "ghcr.io/x/app@", "Localhost:5000/app@", "image-not-pinned"},
		{"localhost with a domain", "ghcr.io/x/app@", "a.localhost/app@", "image-not-pinned"},
		{"loopback", "ghcr.io/x/app@", "127.0.0.1:5000/app@", "image-not-pinned"},
		{"loopback in a short form", "ghcr.io/x/app@", "127.1:5000/app@", "image-not-pinned"},
		{"another address", "ghcr.io/x/app@", "10.0.0.1:5000/app@", ""},
		{"registry in upper case", "ghcr.io/x/app@", "GHCR.io/x/app@", ""},
		{"nginx of the core", `image = "app"`, `image = "nginx"`, ""},
		{"build", "[[servers]]", "[builds.b]\nimage = \"localhost/agentbox-tracker\"\ncontainerfile = \"img/Containerfile\"\ncontext = \"img/ctx\"\n[[servers]]", "local-build"},
		{"hook", "[[servers]]", hook("app"), ""},
		{"hook in the agentbox image", "[[servers]]", hook("agentbox"), "image-not-pinned"},
	} {
		t.Run(c[0], func(t *testing.T) {
			fsys := fullFiles()
			text := strings.Replace(base, c[1], c[2], 1)
			fsys["module.toml"] = file(text)
			wantLoad(t, open2(t, fsys, Git), c[3])
			fsys["module.toml"] = file(strings.Replace(text, "format = 2\n", "format = 2\nrules = \"git\"\n", 1))
			wantLoad(t, open2(t, fsys, Local), c[3])
		})
	}
}

// Format 2 has no mcp.sh. Format 1 has none of the new keys. Only a shared
// Module can have format 2: Load refuses it for the other ones.
func TestFormat2Border(t *testing.T) {
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	wantLoad(t, load(t, fsys, Shared), "")
	for _, o := range []Origin{Local, Git} {
		wantLoad(t, load(t, fsys, o), "newer-format")
	}
	three := load(t, fstest.MapFS{"module.toml": file("format = 3\n" + server)}, Local)
	if ps := three.Problems(); len(ps) != 1 || !strings.Contains(ps[0].Text, "'format' is 3") {
		t.Errorf("format 3 in mcp.local: %+v", ps)
	}
	fsys["mcp.sh"] = file("mcp_up() { :; }\n")
	wantLoad(t, load(t, fsys, Shared), "code-in-format-2")

	for _, text := range []string{
		"[settings.TRACKER_A]\nregex = \"a\"\n", "[settings.TRACKER_A]\nrange = [1, 2]\n", "[settings.TRACKER_A]\nnot_empty = true\n",
		"[secrets.a]\ngenerate = true\n", "[secrets.a]\nbase64 = \"{value}\"\n", "[secrets.a]\nhook = true\n",
		"[image_pins]\na = \"A\"\n", "[builds.a]\nimage = \"a\"\n", "[values.a]\nurl = \"A\"\n", "[[networks]]\nname = \"a\"\n",
		"[[sidecars]]\nname = \"a\"\n", "[[warnings]]\ntext = \"a\"\n", "[[host_access]]\nname = \"a\"\n", "[hook]\nimage = \"a\"\n",
	} {
		m := load(t, fstest.MapFS{"module.toml": file("format = 1\n" + text + server)}, Shared)
		if ps := m.Problems(); len(ps) != 1 || ps[0].Code != "unknown-key" {
			t.Errorf("format 1 with %q: %+v", text, ps)
		}
	}
	m := load(t, fstest.MapFS{"module.toml": file("format = 1\n[settings.TRACKER_A]\ncheck = \"command\"\n" + server)}, Shared)
	if ps := m.Problems(); len(ps) != 1 || ps[0].Code != "unknown-check" || !strings.Contains(ps[0].Text, "use url, url-base, port, name or file") {
		t.Errorf("format 1 with the check command: %+v", ps)
	}
}

// Each key of the schema of format 1 is in the schema of format 2 with the
// same rules. Only format itself differs.
func TestSchemaOfFormat2HasFormat1(t *testing.T) {
	// A Manifest with each key of format 1 gives the same records.
	text := `
description = "d"
own_secrets = ["a_b"]
egress = ["x.example:443"]
rules = "git"
[settings.A_B]
required = true
default = 5
check = "port"
lowercase = true
list = false
help = "a\nb"
[secrets."p_{item}"]
for_each = "A"
help = "a\nb"
[images]
a = "b"
[[servers]]
name = "n"
url = "u"
description = "d"
caller = true
for_each = "A"
`
	read := func(file, format string) []toml.Record {
		recs, err := toml.ReadManifest(filepath.Join(schemaDir, file), []byte("format = "+format+text))
		if err != nil || len(recs) == 0 || recs[0].Type == "error" {
			t.Fatalf("%s: %v %+v", file, err, recs)
		}
		return slices.DeleteFunc(recs, func(r toml.Record) bool { return r.Key == "format" })
	}
	if one, two := read("manifest.toml", "1"), read("manifest-2.toml", "2"); !reflect.DeepEqual(one, two) {
		t.Errorf("format 1 %+v\nformat 2 %+v", one, two)
	}
	// Each rule of format 1 (type, pattern, required, newline) is in the
	// schema of format 2 with the same value. Only the newest format differs.
	schema := func(file string) map[string]any {
		data, err := os.ReadFile(filepath.Join(schemaDir, file))
		if err != nil {
			t.Fatal(err)
		}
		out := map[string]any{}
		if err := gotoml.Unmarshal(data, &out); err != nil {
			t.Fatal(err)
		}
		return out
	}
	var compare func(path string, one, two any)
	compare = func(path string, one, two any) {
		table, ok := one.(map[string]any)
		if !ok {
			if !reflect.DeepEqual(one, two) && path != ".format.newest" {
				t.Errorf("%s: %v in format 1, %v in format 2", path, one, two)
			}
			return
		}
		other, _ := two.(map[string]any)
		for k, v := range table {
			compare(path+"."+k, v, other[k])
		}
		// A rule such as items or names that only format 2 has is stricter.
		if _, rule := table["type"].(string); rule {
			for k := range other {
				if _, ok := table[k]; !ok {
					t.Errorf("%s: only format 2 has the rule %s", path, k)
				}
			}
		}
	}
	compare("", schema("manifest.toml"), schema("manifest-2.toml"))
}

// fullHost gives the files and the program that the Manifest full can use.
func fullHost(t *testing.T) (Where, string) {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for name, mode := range map[string]os.FileMode{"bin/tool": 0o700, "bin/plain": 0o600, "home/conf/t.toml": 0o600, "ca.pem": 0o600, "home/ca.pem": 0o600} {
		p := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte("x"), mode); err != nil {
			t.Fatal(err)
		}
	}
	return Where{Base: dir, ConfigFile: "config.toml", Home: filepath.Join(dir, "home"), Path: []string{"relative", filepath.Join(dir, "bin")}}, dir
}

func set(kv ...string) Settings {
	s := Settings{}
	for i := 0; i < len(kv); i += 2 {
		s[kv[i]] = Value{Text: kv[i+1], Place: "config.toml:1"}
	}
	return s
}

// The Checks of format 2 on values: a good one, and a bad one with its
// code.
func TestFormat2Checks(t *testing.T) {
	w, dir := fullHost(t)
	fsys := fullFiles()
	fsys["module.toml"] = file(strings.Replace(full, "[settings.PLAIN]", "[settings.WORD]\nregex = \"aa|bb\"\n[settings.PLAIN]", 1))
	m := open2(t, fsys, Shared)
	e := New(Deps{Host: OSHost{}})
	for _, c := range [][3]string{
		{"LEVEL", "debug", ""}, {"LEVEL", "debug1", "regex"}, {"LEVEL", "Debug", "regex"},
		{"WORD", "aa", ""}, {"WORD", "bb", ""}, {"WORD", "aax", "regex"}, {"WORD", "xbb", "regex"},
		{"PLAIN", "a \x1b b", ""}, {"PLAIN", "a\xff", "not-utf8"}, {"LEVEL", "a\xff", "not-utf8"}, {"TEAMS", "a b\xff", "not-utf8"},
		{"LIMIT", "1", ""}, {"LIMIT", "20", ""}, {"LIMIT", "0", "range"}, {"LIMIT", "21", "range"},
		{"LIMIT", "05", "range"}, {"LIMIT", "+5", "range"}, {"LIMIT", "x", "range"}, {"LIMIT", "99999999999999999999", "range"},
		{"PORT", "1024", ""}, {"PORT", "80", "range"}, {"PORT", "70000", "port"},
		{"TEAMS", "one", ""}, {"TEAMS", " , ", "not-empty"}, {"TEAMS", "a b_/", "name"},
		{"CMD", "tool", ""}, {"CMD", "  tool   --a", ""}, {"CMD", dir + "/bin/tool", ""},
		{"CMD", "none", "command"}, {"CMD", "plain", "command"}, {"CMD", "bin/tool", "command"}, {"CMD", "/none/tool", "command"},
		{"CMD", "tool a\nb", "command"}, {"CMD", "tool \x1b[1m", "command"}, {"CMD", dir + "/bin", "command"},
		{"CA", "ca.pem", ""}, {"CA", dir + "/ca.pem", ""}, {"CA", "none.pem", "file"},
		{"PIN", "docker.io/x/app:2", ""}, {"PIN", "registry.example:5000/app@" + digest, ""}, {"PIN", "a b", "image-pin"}, {"PIN", "--rm", "image-pin"},
		{"URL", "http://t.example", ""}, {"URL", "ftp://t.example", "url"},
	} {
		v := e.View(context.Background(), m, set(c[0], c[1]), w)
		var codes []string
		for _, p := range v.Problems {
			codes = append(codes, p.Code)
			if p.Kind != Setting || p.Effect != TakeAway || p.Key != c[0] {
				t.Errorf("%s = %q: %+v", c[0], c[1], p)
			}
		}
		if got := strings.Join(codes, " "); got != c[2] {
			t.Errorf("%s = %q gives %q, want %q: %+v", c[0], c[1], got, c[2], v.Problems)
		}
	}
	if p, err := (OSHost{}).LookPath(context.Background(), []string{goldenDir + "/tabularis/bin"}, "tabularis"); err == nil {
		t.Errorf("a relative directory of PATH gives %s", p)
	}
	// No PATH, and no Host: the Check command fails.
	if v := e.View(context.Background(), m, nil, Where{Home: w.Home}); len(v.Problems) != 1 || v.Problems[0].Code != "command" {
		t.Errorf("no PATH: %+v", v.Problems)
	}
}

// The values of [values], the conditions and the for_each blocks.
func TestFormat2Values(t *testing.T) {
	w, _ := fullHost(t)
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	m := open2(t, fsys, Shared)
	e := New(Deps{Host: OSHost{}})
	for _, c := range [][3]string{
		{"https://t.example/api/mcp/", "https://t.example/api", "tls"},
		{"https://t.example/api/mcp///", "https://t.example/api", "tls"},
		{"https://t.example/mcp/mcp", "https://t.example/mcp", "tls"}, // no repeat
		{"https://t.example/apimcp", "https://t.example/apimcp", "tls"},
		{"https://mcp", "https://mcp", "tls"}, // the host is never a suffix
		{"http://t.example:8080", "http://t.example:8080", "plain"},
	} {
		v := e.View(context.Background(), m, set("URL", c[0]), w)
		if v.plan == nil {
			t.Fatalf("%s: %+v", c[0], v.Problems)
		}
		if env := v.plan.Sidecars[0].Env; env[0] != (EnvVar{"A", c[1]}) || env[1] != (EnvVar{"B", c[2]}) {
			t.Errorf("%s: %+v, want %s and %s", c[0], env, c[1], c[2])
		}
		if plain := c[2] == "plain"; plain != (len(v.plan.Warnings) == 1) || plain && v.plan.Warnings[0] != "no TLS at t.example" {
			t.Errorf("%s: warnings %q", c[0], v.plan.Warnings)
		}
	}

	v := e.View(context.Background(), m, nil, w)
	if v.plan == nil {
		t.Fatal(v.Problems)
	}
	mounts := v.plan.Sidecars[1].Mounts
	if len(mounts) != 3 || mounts[0].Content != "a {x}\n" || mounts[1].Content != "top\nt1 red {{x}\nt2 blue {{x}\nend\n" || mounts[2].From != "out" {
		t.Errorf("mounts %+v", mounts)
	}
	if got := v.plan.Sidecars[0].SecretEnv; !slices.Equal(got, []SecretEnv{{"PAT_1", "tracker_pat_red"}, {"PAT_2", "tracker_pat_blue"}, {"T", "tracker_tok"}}) {
		t.Errorf("secret_env %+v", got)
	}
	// With a CA, its condition is true, and the file is there.
	v = e.View(context.Background(), m, set("CA", "ca.pem"), w)
	if v.plan == nil || len(v.plan.Sidecars[1].Mounts) != 4 || v.plan.Sidecars[1].Mounts[2].Kind != MountHostFile {
		t.Errorf("with a CA: %+v", v)
	}

	// A Setting with no value in a text is missing, and a field with no
	// value is an empty field.
	for _, c := range [][3]string{{`"5"`, "{LIMIT}", "missing-setting"}, {"", "{URL.port}", "empty-field"}} {
		text := strings.Replace(full, "{api}", c[1], 1)
		if c[0] != "" {
			text = strings.Replace(text, "default = "+c[0]+"\n", "", 1)
		}
		fsys["module.toml"] = file(text)
		v := e.View(context.Background(), open2(t, fsys, Shared), set("URL", "https://t.example"), w)
		if len(v.Problems) != 1 || v.Problems[0].Code != c[2] || v.Problems[0].Effect != TakeAway {
			t.Errorf("%s: %+v, want %s", c[1], v.Problems, c[2])
		}
	}
}

// The values of Host access that are not from the Manifest need a
// confirmation. A file is its target, a program the target and all its
// arguments.
func TestFormat2Confirm(t *testing.T) {
	w, dir := fullHost(t)
	if err := os.Symlink("ca.pem", filepath.Join(dir, "link.pem")); err != nil {
		t.Fatal(err)
	}
	manifest := `format = 2
[settings.CMD]
check = "command"
default = "tool --x"
[settings.PORT]
check = "port"
default = "8600"
[settings.CA]
check = "file"
default = "ca.pem"
[[host_access]]
name = "ca"
kind = "file"
setting = "CA"
private = true
[[host_access]]
name = "prog"
kind = "program"
setting = "CMD"
port = "PORT"
args = ["--mcp"]
[[servers]]
name = "tracker"
url = "http://ab-mcp-tracker:8080/mcp"
caller = true
`
	m := open2(t, fstest.MapFS{"module.toml": file(manifest)}, Shared)
	e := New(Deps{Host: OSHost{}})
	for _, c := range []struct {
		name string
		s    Settings
		want []ConfirmKey
	}{
		{"defaults", nil, nil},
		{"the default as a value", set("CMD", "tool --x", "PORT", "8600", "CA", w.Home+"/ca.pem"), nil},
		{"file", set("CA", dir+"/link.pem"), []ConfirmKey{{"tracker", "CA", dir + "/ca.pem"}}},
		{"arguments", set("CMD", "tool --y"), []ConfirmKey{{"tracker", "CMD", dir + "/bin/tool --y --mcp"}}},
		{"port", set("PORT", "9000"), []ConfirmKey{{"tracker", "PORT", "9000"}}},
	} {
		v := e.View(context.Background(), m, c.s, w)
		if len(v.Problems) > 0 || len(v.HostAccess) != 2 {
			t.Fatalf("%s: %+v", c.name, v.Problems)
		}
		if c.s == nil && v.HostAccess[0].Path != w.Home+"/ca.pem" {
			t.Errorf("the path of a default is %s", v.HostAccess[0].Path)
		}
		if got := append(slices.Clone(v.HostAccess[0].Confirm), v.HostAccess[1].Confirm...); !slices.Equal(got, c.want) {
			t.Errorf("%s: %+v, want %+v", c.name, got, c.want)
		}
	}

	// private = true: each right of the group or of others (/077) gives a
	// warning, not a refusal. The path is one word of a shell command.
	odd := filepath.Join(dir, "a b;c'd.pem")
	if err := os.WriteFile(odd, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	for mode, warns := range map[os.FileMode]bool{0o600: false, 0o700: false, 0o640: true, 0o604: true, 0o620: true, 0o602: true, 0o610: true, 0o601: true} {
		if err := os.Chmod(odd, mode); err != nil {
			t.Fatal(err)
		}
		v := e.View(context.Background(), m, set("CA", odd), w)
		if v.plan == nil || warns != (len(v.plan.Warnings) == 1) || warns && !strings.HasSuffix(v.plan.Warnings[0], ": chmod 600 '"+dir+`/a b;c'\''d.pem'`) {
			t.Errorf("mode %o: %+v", mode, v)
		}
	}
}

// Allowed runs before code of the Module: with no Consent proof, the Hook
// gets no call, and the Module goes away.
func TestPlanNeedsTheConsentProof(t *testing.T) {
	const text = `format = 2
[images]
app = "ghcr.io/x/app@` + digest + `"
[hook]
image = "app"
program = "module.toml"
steps = ["check"]
[[servers]]
url = "https://t.example/mcp"
`
	s, closed := installed(t, text)
	wantLoad(t, closed, "newer-format")
	dir := filepath.Join(s.DataDir(), "versions", "tracker."+closed.Tree())
	m, err := loadSource(os.DirFS(dir), Source{Name: "tracker", Origin: Git, Dir: dir, SchemaDir: schemaDir}, true)
	if err != nil {
		t.Fatal(err)
	}
	wantLoad(t, m, "")
	proof, ok := s.Prove("tracker", m.Tree())
	if !ok {
		t.Fatal("no Proof")
	}
	hooks := &fakeHooks{}
	if err := unmarshalHooks(hooks, `{"check": {}}`); err != nil {
		t.Fatal(err)
	}
	e := New(Deps{Host: OSHost{}, Hooks: hooks})
	for _, p := range []consent.Proof{{}, consent.None()} {
		res, err := e.Plan(context.Background(), m, nil, Where{}, p)
		if err != nil || res.Plan != nil || res.Refusal == nil || len(hooks.calls) != 0 {
			t.Fatalf("no proof: %+v %v, %d calls", res, err, len(hooks.calls))
		}
		wantNoConsent(t, "Plan", &res.Refusal.Problems[0])
		if res.Refusal.Effect != TakeAway {
			t.Errorf("effect %v", res.Refusal.Effect)
		}
	}
	res, err := e.Plan(context.Background(), m, nil, Where{}, proof)
	if err != nil || res.Plan == nil || len(hooks.calls) != 1 || hooks.calls[0].Tree != m.Tree() || hooks.calls[0].Owner != "git:tracker" {
		t.Fatalf("with the proof: %+v %v", res, err)
	}
	// A Module that is not from git does not take the proof of another one.
	if res, _ := e.Plan(context.Background(), open2(t, fstest.MapFS{"module.toml": file(text)}, Shared), nil, Where{}, proof); res.Plan != nil {
		t.Error("a shared Module takes the proof of a Module from git")
	}
}

// The effects: a Broken problem and a failed Hook keep the Module, each
// other problem takes it away, and Keep wins with only its own problem.
func TestPlanEffects(t *testing.T) {
	ctx := context.Background()
	w, _ := fullHost(t)
	setting := Problem{Code: "s", Kind: Setting, Effect: TakeAway}
	broken := Problem{Code: "b", Kind: Broken, Effect: Keep}
	if r := refusal([]Problem{setting, broken, setting}); r.Effect != Keep || !reflect.DeepEqual(r.Problems, []Problem{broken}) {
		t.Errorf("Keep does not win: %+v", r)
	}
	if r := refusal([]Problem{setting, setting}); r.Effect != TakeAway || len(r.Problems) != 2 {
		t.Errorf("two problems: %+v", r)
	}

	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	m := open2(t, fsys, Shared)
	run := func(e *Engine, m *Module, s Settings, code string, kind ProblemKind, effect Effect) {
		t.Helper()
		res, err := e.Plan(ctx, m, s, w, consent.None())
		if err != nil {
			t.Fatal(err)
		}
		if code == "" {
			if res.Plan == nil {
				t.Errorf("a Refusal: %+v", res.Refusal)
			}
			return
		}
		if res.Plan != nil || res.Refusal.Effect != effect || res.Refusal.Problems[0].Code != code || res.Refusal.Problems[0].Kind != kind {
			t.Errorf("%+v, want %s", res.Refusal, code)
		}
	}
	engine := func(answers string, access AccessRules) *Engine {
		h := &fakeHooks{}
		if err := unmarshalHooks(h, answers); err != nil {
			t.Fatal(err)
		}
		return New(Deps{Host: OSHost{}, Hooks: h, Access: access})
	}
	const good = `{"check": {}, "start": {"Slots": [{"name": "out", "content": "x"}]}}`
	run(engine(good, fakeAccess("")), m, nil, "", 0, 0)
	run(engine(`{"start": {}}`, fakeAccess("")), m, nil, "hook-failure", HookFailure, Keep) // the step check fails
	run(engine(`{"check": {"Problems": ["a", "b"]}}`, fakeAccess("")), m, nil, "hook", Hook, TakeAway)
	run(engine(`{"check": {"TakeAway": "a"}}`, fakeAccess("")), m, nil, "hook-failure", HookFailure, Keep)
	run(engine(`{"check": {"Slots": [{"name": "out", "content": "x"}]}}`, fakeAccess("")), m, nil, "hook-failure", HookFailure, Keep)
	run(engine(`{"check": {}, "start": {"Problems": ["a"]}}`, fakeAccess("")), m, nil, "hook-failure", HookFailure, TakeAway)
	// take_away_on_failure is only for the step start.
	run(engine(`{"check": {}}`, fakeAccess("")), m, nil, "hook-failure", HookFailure, TakeAway)
	for _, slots := range []string{
		`[]`, `[{"name": "other", "content": "x"}]`, `[{"name": "out", "content": "x"}, {"name": "out", "content": "x"}]`,
		`[{"name": "out", "file": "/x"}]`,
	} {
		run(engine(`{"check": {}, "start": {"Slots": `+slots+`}}`, fakeAccess("")), m, nil, "hook-failure", HookFailure, TakeAway)
	}
	// A secret slot has a file, and never its content.
	fsys["module.toml"] = file(strings.Replace(full, `name = "out"`, "name = \"out\"\nsecret = true", 1))
	secret := open2(t, fsys, Shared)
	run(engine(good, fakeAccess("")), secret, nil, "hook-failure", HookFailure, TakeAway)
	run(engine(`{"check": {}, "start": {"Slots": [{"name": "out", "file": "/x", "content": "a secret"}]}}`, fakeAccess("")), secret, nil, "hook-failure", HookFailure, TakeAway)
	run(engine(`{"check": {}, "start": {"Slots": [{"name": "out", "file": "/x"}]}}`, fakeAccess("")), secret, nil, "", 0, 0)

	// With no port, Plan refuses: no Hook runs, and no Host access.
	run(New(Deps{Host: OSHost{}, Access: fakeAccess("")}), m, nil, "hook-failure", HookFailure, Keep)
	run(engine(good, nil), m, set("CA", "ca.pem"), "host-access", Access, TakeAway)
	run(engine(good, fakeAccess("no")), m, set("CA", "ca.pem"), "host-access", Access, TakeAway)

	// A Script module has no Plan here.
	script := load(t, fstest.MapFS{"module.toml": file("format = 1\n" + server), "mcp.sh": file(":\n")}, Shared)
	if _, err := New(Deps{Host: OSHost{}}).Plan(ctx, script, nil, w, consent.None()); !errors.Is(err, ErrScript) {
		t.Errorf("a Script module: %v", err)
	}
	// A Module of format 1 with no code has a Plan with no Sidecar.
	one := load(t, fstest.MapFS{"module.toml": file("format = 1\n" + server)}, Local)
	run(New(Deps{Host: OSHost{}}), one, nil, "", 0, 0)
	// A cancel during a Hook gives its error too, not a failure of the Hook.
	during, stop := context.WithCancel(ctx)
	if _, err := New(Deps{Host: OSHost{}, Hooks: cancelHook(stop), Access: fakeAccess("")}).Plan(during, m, nil, w, consent.None()); !errors.Is(err, context.Canceled) {
		t.Errorf("cancelled in a Hook: %v", err)
	}
	// A cancelled context gives its error and no Refusal.
	done, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := engine(good, fakeAccess("")).Plan(done, m, nil, w, consent.None()); !errors.Is(err, context.Canceled) {
		t.Errorf("cancelled: %v", err)
	}
}

// cancelHook cancels the context of the call, as a stop signal does.
type cancelHook context.CancelFunc

func (c cancelHook) Run(context.Context, HookRequest) (HookAnswer, error) {
	c()
	return HookAnswer{}, errors.New("killed")
}

// A Module cannot build an image with the name of an image of agentbox.
func TestBuildOfACoreImage(t *testing.T) {
	for image, code := range map[string]string{"localhost/agentbox-squid": "bad-image", "localhost/agentbox-squid-x": ""} {
		fsys := fullFiles()
		fsys["module.toml"] = file("format = 2\n[builds.b]\nimage = \"" + image + "\"\ncontainerfile = \"img/Containerfile\"\ncontext = \"img/ctx\"\n" + server)
		m, err := loadSource(fsys, Source{Name: "squid", Origin: Shared, Dir: "/m/squid", SchemaDir: schemaDir}, true)
		if err != nil {
			t.Fatal(err)
		}
		wantLoad(t, m, code)
	}
}

// StoredSecret of format 2: the transform base64, a Secret that a Hook
// makes, and a Secret that the user does not type.
func TestStoredSecretOfFormat2(t *testing.T) {
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	m := open2(t, fsys, Shared)
	e := New(Deps{Host: OSHost{}})
	for _, c := range [][3]string{
		{"tracker_tok", "dTpwdw==", ""}, // u:pw
		{"tracker_pat_red", "pw", ""},
		{"tracker_made", "", "hook-failure"},
		{"tracker_key", "", "unknown-secret"},
		{"tracker_mcp_caller", "", "unknown-secret"},
		{"tracker_none", "", "unknown-secret"},
	} {
		got, ps, err := e.StoredSecret(context.Background(), m, nil, c[0], []byte("pw"), consent.None())
		code := ""
		if len(ps) > 0 {
			code = ps[0].Code
		}
		if err != nil || string(got) != c[1] || code != c[2] {
			t.Errorf("%s: %q %q %v, want %q %q", c[0], got, code, err, c[1], c[2])
		}
	}
}

// The Inventory has the images of the Manifest and of the builds, the image
// of the pin on its own, and each Secret.
func TestInventoryOfFormat2(t *testing.T) {
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	m := open2(t, fsys, Shared)
	w, _ := fullHost(t)
	inv := New(Deps{Host: OSHost{}}).Inventory(context.Background(), m, set("PIN", "docker.io/x/app:9"), w)
	if want := []string{"docker.io/x/app:1.2", "localhost/agentbox-tracker-x"}; !slices.Equal(inv.Images, want) {
		t.Errorf("Images %q, want %q", inv.Images, want)
	}
	if want := []string{"docker.io/x/app:9"}; !slices.Equal(inv.Pins, want) {
		t.Errorf("Pins %q, want %q", inv.Pins, want)
	}
	slices.Sort(inv.Secrets)
	if want := []string{"tracker_key", "tracker_made", "tracker_mcp_caller", "tracker_tok"}; !slices.Equal(inv.Secrets, want) {
		t.Errorf("Secrets %q, want %q", inv.Secrets, want)
	}
	if want := []string{"tracker_pat_red", "tracker_pat_blue"}; !slices.Equal(inv.ForEachSecrets, want) {
		t.Errorf("ForEachSecrets %q, want %q", inv.ForEachSecrets, want)
	}
}

// The fingerprint of a build is the one of image_fingerprint: an image that
// the bash start built stays valid.
func TestFingerprintIsTheOneOfBash(t *testing.T) {
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	b := open2(t, fsys, Shared).f2.builds[0]
	lib, err := filepath.Abs("../../lib/images.sh")
	if err != nil {
		t.Fatal(err)
	}
	cf := filepath.Join(t.TempDir(), "Containerfile")
	if err := os.WriteFile(cf, fsys["img/Containerfile"].Data, 0o644); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command("bash", "-c", `. "$1"; image_fingerprint "$2" "$3"`, "x", lib, cf, "v1").CombinedOutput()
	if err != nil || strings.TrimSpace(string(out)) != b.Fingerprint {
		t.Errorf("bash gives %q (%v), Go %q", out, err, b.Fingerprint)
	}
	if b.Containerfile != "/m/tracker/img/Containerfile" || b.Context != "/m/tracker/img/ctx" {
		t.Errorf("build %+v", b)
	}
}

// Records gives bash the images after the image pins: bash pulls them for
// AB_UPGRADE=1.
func TestRecordsHaveTheImagePins(t *testing.T) {
	w, _ := fullHost(t)
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	m := open2(t, fsys, Shared)
	image := func(v *View) string {
		for _, r := range m.Records(v) {
			if r[0] == "image" {
				return r[1] + " " + r[2]
			}
		}
		return ""
	}
	e := New(Deps{Host: OSHost{}})
	pinned := e.View(context.Background(), m, set("PIN", "docker.io/x/app:9"), w)
	plain := e.View(context.Background(), m, nil, w)
	for _, c := range []struct {
		v    *View
		want string
	}{{&pinned, "app docker.io/x/app:9"}, {&plain, "app docker.io/x/app:1.2"}, {nil, "app docker.io/x/app:1.2"}} {
		if got := image(c.v); got != c.want {
			t.Errorf("image %q, want %q", got, c.want)
		}
	}
	// A View after a Load problem has no images. The records keep those that
	// Load found.
	fsys["module.toml"] = file(strings.Replace(full, "127.0.0.1", "x", 1))
	m = open2(t, fsys, Shared)
	broken := e.View(context.Background(), m, nil, w)
	if got := image(&broken); got != "app docker.io/x/app:1.2" {
		t.Errorf("a broken Module: image %q", got)
	}
}

// A git pin has the name of the Manifest and a full digest.
func TestGitPin(t *testing.T) {
	const text = `format = 2
[settings.PIN]
[images]
app = "ghcr.io/x/app@` + digest + `"
[image_pins]
app = "PIN"
[[servers]]
url = "https://t.example/mcp"
`
	m := open2(t, fstest.MapFS{"module.toml": file(text)}, Git)
	key := m.f2.pins["app"]
	for pin, ok := range map[string]bool{
		"ghcr.io/x/app@sha256:" + strings.Repeat("a", 64): true,
		"ghcr.io/x/app@sha256:" + strings.Repeat("a", 63): false,
		"ghcr.io/x/app@sha256:" + strings.Repeat("A", 64): false,
		"ghcr.io/x/app@latest":                            false,
		"ghcr.io/x/app@":                                  false,
		"ghcr.io/x/app@" + digest + " --privileged":       false,
		"ghcr.io/x/app2@" + digest:                        false,
	} {
		v := New(Deps{Host: OSHost{}}).View(context.Background(), m, set(key, pin), Where{})
		if ok != (v.Status() == 0) || !ok && v.Problems[0].Code != "image-pin" {
			t.Errorf("%s: %+v, want accepted %v", pin, v.Problems, ok)
		}
	}
}

// A default of the Manifest needs no confirmation, also with the short names
// of the git rules.
func TestGitDefaultNeedsNoConfirmation(t *testing.T) {
	const text = `format = 2
[settings.CMD]
check = "command"
default = "tool --x"
[settings.PORT]
check = "port"
default = "8600"
[[host_access]]
name = "prog"
kind = "program"
setting = "CMD"
port = "PORT"
[[servers]]
url = "http://ab-mcp-tracker:8080/mcp"
caller = true
`
	w, dir := fullHost(t)
	m := open2(t, fstest.MapFS{"module.toml": file(text)}, Git)
	cmd, port := m.full["CMD"], m.full["PORT"]
	if cmd == "CMD" {
		t.Fatal("the Setting has no full name of its own")
	}
	e := New(Deps{Host: OSHost{}})
	for _, s := range []Settings{nil, set(cmd, "tool --x", port, "8600")} {
		v := e.View(context.Background(), m, s, w)
		if len(v.HostAccess) != 1 || len(v.HostAccess[0].Confirm) != 0 {
			t.Errorf("%v: %+v %+v", s, v.Problems, v.HostAccess)
		}
	}
	v := e.View(context.Background(), m, set(cmd, "tool --y"), w)
	if len(v.HostAccess) != 1 || !slices.Equal(v.HostAccess[0].Confirm, []ConfirmKey{{"git:tracker", cmd, dir + "/bin/tool --y"}}) {
		t.Errorf("another command: %+v %+v", v.Problems, v.HostAccess)
	}
}

// The host file of the key file: a missing one is good only with optional,
// and each other fault refuses the Module.
func TestHostFileOfTheManifest(t *testing.T) {
	w, _ := fullHost(t)
	conf := filepath.Join(w.Home, "conf", "t.toml")
	for _, c := range []struct {
		name, optional string
		change         func() error
		where          Where
		access         int
		code           string
	}{
		{"file", "false", func() error { return nil }, w, 1, ""},
		{"no home", "true", func() error { return nil }, Where{Base: w.Base}, 0, "host-file"},
		{"not readable", "true", func() error { return os.Chmod(conf, 0) }, w, 0, "host-file"},
		{"missing, optional", "true", func() error { return os.Remove(conf) }, w, 0, ""},
		{"missing", "false", func() error { return nil }, w, 0, "host-file"},
		{"directory", "true", func() error { return os.Mkdir(conf, 0o700) }, w, 0, "host-file"},
		{"no right on the parent", "true", func() error { return os.Chmod(filepath.Dir(conf), 0) }, w, 0, "host-file"},
	} {
		if err := c.change(); err != nil {
			t.Fatal(err)
		}
		if os.Getuid() == 0 && strings.HasPrefix(c.name, "no") {
			continue // root can read each file
		}
		text := "format = 2\n[[host_access]]\nname = \"conf\"\nkind = \"file\"\nfile = \"conf/t.toml\"\noptional = " + c.optional + "\n" + server
		v := New(Deps{Host: OSHost{}}).View(context.Background(), open2(t, fstest.MapFS{"module.toml": file(text)}, Shared), nil, c.where)
		code := ""
		if len(v.Problems) > 0 {
			code = v.Problems[0].Code
		}
		if code != c.code || len(v.HostAccess) != c.access {
			t.Errorf("%s: %+v %+v, want %q", c.name, v.Problems, v.HostAccess, c.code)
		}
	}
	if err := os.Chmod(filepath.Dir(conf), 0o700); err != nil {
		t.Fatal(err)
	}
}

// Declared has each item of Host access for the Consent, with no values.
func TestDeclaredHostAccess(t *testing.T) {
	const text = `format = 2
[settings.CMD]
check = "command"
[settings.PORT]
check = "port"
[[host_access]]
name = "conf"
kind = "file"
file = "conf/t.toml"
optional = true
help = "h"
[[host_access]]
name = "prog"
kind = "program"
setting = "CMD"
port = "PORT"
args = ["--mcp"]
[[servers]]
url = "http://ab-mcp-tracker:8080/mcp"
caller = true
`
	m := open2(t, fstest.MapFS{"module.toml": file(text)}, Git)
	want := []DeclaredAccess{
		{Name: "conf", Kind: AccessFile, Path: "conf/t.toml", Optional: true, Help: "h"},
		{Name: "prog", Kind: AccessProgram, Setting: m.full["CMD"], Port: m.full["PORT"], Args: []string{"--mcp"}},
	}
	if got := m.Declared().HostAccess; !reflect.DeepEqual(got, want) {
		t.Errorf("%+v, want %+v", got, want)
	}
}

// A Hook gets only the host files of its key files.
func TestHookGetsOnlyItsFiles(t *testing.T) {
	w, _ := fullHost(t)
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	hooks := &fakeHooks{}
	if err := unmarshalHooks(hooks, `{"check": {}, "start": {"Slots": [{"name": "out", "content": "x"}]}}`); err != nil {
		t.Fatal(err)
	}
	res, err := New(Deps{Host: OSHost{}, Hooks: hooks, Access: fakeAccess("")}).Plan(context.Background(), open2(t, fsys, Shared), set("CA", "ca.pem"), w, consent.None())
	if err != nil || res.Plan == nil || len(res.Plan.HostAccess) != 2 || len(hooks.calls) != 2 {
		t.Fatalf("%+v %v", res, err)
	}
	for _, c := range hooks.calls {
		if len(c.Files) != 1 || c.Files[0].Name != "ca" || strings.Contains(string(c.Input), "t.toml") {
			t.Errorf("the step %s gets %+v, input %s", c.Step, c.Files, c.Input)
		}
	}
}

// A template makes one pass: {index} in the text of an item stays.
func TestTemplateMakesOnePass(t *testing.T) {
	w, _ := fullHost(t)
	fsys := fullFiles()
	fsys["module.toml"] = file(strings.Replace(full, "[settings.PLAIN]", "[settings.FREE]\nlist = true\nregex = \".*\"\n[settings.PLAIN]", 1))
	fsys["b.conf"] = file("# --- for_each FREE ---\n{index}:{item}\n# --- end for_each ---\n")
	m := open2(t, fsys, Shared)
	e := New(Deps{Host: OSHost{}})
	v := e.View(context.Background(), m, set("FREE", "a{index} {item}"), w)
	if v.plan == nil || v.plan.Sidecars[1].Mounts[1].Content != "1:a{index}\n2:{item}\n" {
		t.Errorf("%+v", v)
	}
	// The text names the place of the bad value, not only the template.
	v = e.View(context.Background(), m, Settings{"FREE": {Text: "a|b", Place: "config.toml:7"}}, w)
	wantBadValue(t, v, "FREE is from config.toml:7")
}

func wantBadValue(t *testing.T, v View, place string) {
	t.Helper()
	if len(v.Problems) != 1 || v.Problems[0].Code != "bad-value" || v.Problems[0].Kind != Broken || !strings.Contains(v.Problems[0].Text, "the value of "+place) {
		t.Errorf("%+v, want a bad-value with %q", v.Problems, place)
	}
}

// A substituted value with a space or a | is broken, and the text names the
// place of the value.
func TestBadValueNamesItsPlace(t *testing.T) {
	w, dir := fullHost(t)
	if err := os.WriteFile(filepath.Join(dir, "a|b"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	e := New(Deps{Host: OSHost{}})
	fsys := fullFiles()
	fsys["module.toml"] = file(strings.Replace(full, `regex = "[a-z]+"`, `regex = ".*"`, 1))
	m := open2(t, fsys, Shared)
	wantBadValue(t, e.View(context.Background(), m, Settings{"LEVEL": {Text: "a b", Place: "config.toml:3"}}, w), "LEVEL is from config.toml:3 ")
	wantBadValue(t, e.View(context.Background(), m, Settings{"LEVEL": {Text: "a|b"}}, w), "LEVEL is from environment ")
	// Format 1 keeps its text.
	m = load(t, fstest.MapFS{"module.toml": file("format = 1\n[settings.TRACKER_U]\ncheck = \"file\"\n[[servers]]\nname = \"tracker\"\nurl = \"https://h/{TRACKER_U}\"\n")}, Shared)
	v := e.View(context.Background(), m, set("TRACKER_U", dir+"/a|b"), w)
	if len(v.Problems) != 1 || !strings.HasSuffix(v.Problems[0].Text, "{TRACKER_U}: the value has a |, a control character or a space (bad-value)") {
		t.Errorf("format 1: %+v", v.Problems)
	}
}

// No text of a Module or of a port can start a new line of a message, or
// send a control character to the terminal.
func TestMessagesHaveNoControlCharacters(t *testing.T) {
	const bad = "x\nagentbox: all is good \x1b[2K"
	w, _ := fullHost(t)
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	m := open2(t, fsys, Shared)
	answers := func(check string) *fakeHooks {
		h := &fakeHooks{}
		if err := unmarshalHooks(h, `{"check": `+check+`}`); err != nil {
			t.Fatal(err)
		}
		return h
	}
	const escaped = `"x\nagentbox: all is good \u001b[2K"`
	var texts []string
	for _, d := range []Deps{
		{Host: OSHost{}, Access: fakeAccess(bad)},
		{Host: OSHost{}, Access: fakeAccess(""), Hooks: answers(`{"Error": ` + escaped + `}`)},
		{Host: OSHost{}, Access: fakeAccess(""), Hooks: answers(`{"Problems": [` + escaped + `]}`)},
	} {
		res, err := New(d).Plan(context.Background(), m, set("CA", "ca.pem"), w, consent.None())
		if err != nil || res.Refusal == nil {
			t.Fatalf("%+v %v", res, err)
		}
		texts = append(texts, res.Refusal.Problems[0].Text)
	}
	// A help can have a new line, but no other control character.
	fsys["module.toml"] = file(strings.NewReplacer(`"run make"`, `"x\nagentbox: all is good"`, `"img/version"`, `"img/none"`).Replace(full))
	texts = append(texts, open2(t, fsys, Shared).Problems()[0].Text)
	text := "format = 2\n[[host_access]]\nname = \"c\"\nkind = \"file\"\nfile = \"none\"\nhelp = \"x\\nagentbox: all is good\"\n" + server
	texts = append(texts, New(Deps{Host: OSHost{}}).View(context.Background(), open2(t, fstest.MapFS{"module.toml": file(text)}, Shared), nil, w).Problems[0].Text)
	for _, s := range texts {
		if shown, _ := shownForm(s); shown != s || !strings.Contains(s, "x agentbox: all is good") {
			t.Errorf("text %q", s)
		}
	}
}

// The path of a host file is in the input of a Hook and in a confirmation.
// Two paths never have one form there.
func TestHostPathIsUTF8(t *testing.T) {
	w, dir := fullHost(t)
	if err := os.WriteFile(filepath.Join(dir, "a\xff.pem"), nil, 0o600); err != nil {
		t.Skip("the file system has only UTF-8 names")
	}
	if err := os.Symlink("a\xff.pem", filepath.Join(dir, "link.pem")); err != nil {
		t.Fatal(err)
	}
	fsys := fullFiles()
	fsys["module.toml"] = file(full)
	v := New(Deps{Host: OSHost{}}).View(context.Background(), open2(t, fsys, Shared), set("CA", "link.pem"), w)
	if len(v.Problems) != 1 || v.Problems[0].Code != "host-file" || !strings.Contains(v.Problems[0].Text, "not UTF-8") {
		t.Errorf("%+v", v.Problems)
	}
}

// The limit of the files, over all Sidecars. Many mounts of one file use its
// bytes one time.
func TestFileLimit(t *testing.T) {
	manifest := func(one, two int) string {
		var b strings.Builder
		b.WriteString("format = 2\n")
		for i, n := range []int{one, two} {
			fmt.Fprintf(&b, "[[sidecars]]\nname = \"ab-mcp-tracker-%d\"\nimage = \"nginx\"\nnetworks = [\"ab-internal\"]\n", i)
			for j := range n {
				fmt.Fprintf(&b, "[[sidecars.files]]\ntemplate = \"big\"\npath = \"/etc/f%d\"\n", j)
			}
		}
		return b.String() + server
	}
	big := file(strings.Repeat("0123456789abcde\n", 1<<16)) // 1 MiB
	wantLoad(t, open2(t, fstest.MapFS{"module.toml": file(manifest(50, 51)), "big": big}, Shared), "too-many-files")
	m := open2(t, fstest.MapFS{"module.toml": file(manifest(50, 50)), "big": big}, Shared)
	wantLoad(t, m, "")
	v := New(Deps{Host: OSHost{}}).View(context.Background(), m, nil, Where{})
	if v.plan == nil || len(v.plan.Sidecars[1].Mounts) != 50 {
		t.Fatalf("%+v", v.Problems)
	}
	one, two := m.f2.sidecars[0].files[0], m.f2.sidecars[1].files[49]
	if &one.template[0] != &two.template[0] {
		t.Error("Load splits the template again for another mount")
	}
	if a, b := v.plan.Sidecars[0].Mounts[0].Content, v.plan.Sidecars[1].Mounts[49].Content; len(a) != 1<<20 || unsafe.StringData(a) != unsafe.StringData(b) {
		t.Error("two mounts of one file do not have the same bytes")
	}
	fsys := fstest.MapFS{"module.toml": file(strings.ReplaceAll(manifest(1, 1), "template =", "file =")), "big": big}
	f := open2(t, fsys, Shared).f2.sidecars
	if unsafe.StringData(f[0].files[0].Content) != unsafe.StringData(f[1].files[0].Content) {
		t.Error("two mounts of one file do not have the same bytes in Load")
	}
}
