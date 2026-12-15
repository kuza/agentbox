package toml

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// The golden cases of tests/toml run through "agentbox internal toml-read"
// in tests/run.sh (test_toml_conformance). These tests are a help for the
// work on this package.

const testSchema = `
format = { type = "int", required = true, newest = 1 }
names = { type = "list", items = '^[a-z]+$' }
[servers]
type = "array-of-tables"
[servers.keys]
url = { type = "string", required = true }
[settings]
type = "table"
[settings.keys."*"]
type = "table"
names = '^[A-Z]+$'
[settings.keys."*".keys]
help = { type = "string", newline = true }
`

func read(t *testing.T, kind, schema, file string) []string {
	t.Helper()
	dir := t.TempDir()
	s, f := filepath.Join(dir, "schema.toml"), filepath.Join(dir, "file.toml")
	if err := os.WriteFile(s, []byte(schema), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f, []byte(file), 0o600); err != nil {
		t.Fatal(err)
	}
	recs, err := Read(s, kind, f)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, r := range recs {
		out = append(out, strings.Join(r.Fields(), "|"))
	}
	return out
}

func TestManifestValuesAndLines(t *testing.T) {
	got := read(t, "manifest", testSchema, strings.Join([]string{
		"format = 1",
		"names = ['a', 'b']",
		"[settings.B]",
		`help = "x\ny"`,
		"[settings.A]",
		"[[servers]]",
		`url = "u0"`,
		"[[servers]]",
		`url = "u1"`,
	}, "\n"))
	want := []string{
		"value|format|1|1|1",
		"value|names|2|2|a b",
		"value|settings|3|3|B A",
		"value|settings.B.help|3|3|x\ny",
		"value|servers.#|6|6|2",
		"value|servers.0.url|6|6|u0",
		"value|servers.1.url|8|8|u1",
	}
	if !slices.Equal(got, want) {
		t.Errorf("got\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

// The errors come in the order of the keys in the file, and a bad file
// gives no value.
func TestManifestErrorsInFileOrder(t *testing.T) {
	got := read(t, "manifest", testSchema, strings.Join([]string{
		"format = 1",
		"zz = 1",
		"names = ['A']",
		"servers = [{url = 'x'}, {}]",
		"[settings.bad]",
	}, "\n"))
	want := []string{
		"error|unknown-key|2|2|unknown key 'zz'",
		"error|bad-name|3|3|'names': each item must match ^[a-z]+$",
		"error|missing-key|0|0|the key 'servers.1.url' is missing",
		"error|bad-name|5|5|'settings.bad': the name must match ^[A-Z]+$",
	}
	if !slices.Equal(got, want) {
		t.Errorf("got\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

func TestSyntaxErrorLine(t *testing.T) {
	for _, c := range []struct{ file, want string }{
		{"a = [\n  'x',\n", "2"},
		{"a = 1\na = 2\n", "2"},
		{"a = 1\n\xff\n", "2"},
	} {
		got := read(t, "flat", "a = { type = 'list' }", c.file)
		if len(got) != 1 || !strings.HasPrefix(got[0], "error|syntax|"+c.want+"|") {
			t.Errorf("%q: got %q, want a syntax error on line %s", c.file, got, c.want)
		}
	}
}

// A line in a multi-line inline table (TOML 1.1) can look like a
// top-level key. The error of the top-level key names its own line.
func TestKeyLineAfterMultiLineInlineTable(t *testing.T) {
	schema := "on = { type = 'bool' }\nX = { type = 'string' }\n"
	for _, c := range []struct {
		name string
		file []string
		want []string
	}{
		{"bare key", []string{"X = { a = 1,", "  on = 2 }", "on = 1.5"}, []string{
			"error|table|1|1|'X': a table is not allowed",
			"error|float|3|3|'on': a float is not allowed; use quotes",
		}},
		{"quoted key", []string{"X = { a = 1,", `  "on" = 2 }`, `"on" = true`}, []string{
			"error|table|1|1|'X': a table is not allowed",
			"error|quoted-key|3|3|a key in quotes is not allowed",
		}},
		{"dotted key", []string{"X = { a = 1,", "  on.x = 2 }", "on.y = true"}, []string{
			"error|table|1|1|'X': a table is not allowed",
			"error|dot-in-key|3|3|a key with a dot is not allowed",
		}},
	} {
		got := read(t, "flat", schema, strings.Join(c.file, "\n"))
		if !slices.Equal(got, c.want) {
			t.Errorf("%s: got\n%s\nwant\n%s", c.name, strings.Join(got, "\n"), strings.Join(c.want, "\n"))
		}
	}
}

func TestShown(t *testing.T) {
	for in, want := range map[string]string{
		"a\x1bb":       `a\x1bb`,
		"\n\t":         `\x0a\x09`,
		"\u009b":       `\x9b`,
		"\u202e x":     "<U+202E> x",
		"\u2066\u00e9": "<U+2066>\u00e9",
		"\x00":         `\x00`,
		"\u00a0":       "\u00a0",
	} {
		if got := shown(in); got != want {
			t.Errorf("shown(%q) = %q, want %q", in, got, want)
		}
	}
}
