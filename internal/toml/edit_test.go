package toml

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// The line edit runs through the save of agentbox setup in tests/run.sh
// (test_setup_save_forms and the other tests of agentbox setup). These
// tests are a help for the work on this package.

func setLineFile(t *testing.T, file string, e Edit) (string, bool, error) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "config.toml")
	if err := os.WriteFile(path, []byte(file), 0o600); err != nil {
		t.Fatal(err)
	}
	if e.Name == "" {
		e.Name = "config.toml"
	}
	out, changed, err := SetLine(filepath.Join("..", "..", "lib", "toml-schema", "config.toml"), path, e)
	return string(out), changed, err
}

func TestSetLineKeepsCommentsAndLines(t *testing.T) {
	file := "# mine\nAB_MCP = [\"a\"]  # the modules\n\n#AB_TRIVY = false\nGRAFANA_URL = 'x#y' # note\n"
	cases := []struct {
		name string
		edit Edit
		want string
	}{
		{"list", Edit{Key: "AB_MCP", Value: "a, b c"},
			"# mine\nAB_MCP = [\"a\", \"b\", \"c\"]  # the modules\n\n#AB_TRIVY = false\nGRAFANA_URL = 'x#y' # note\n"},
		{"example line", Edit{Key: "AB_TRIVY", Value: "1"},
			"# mine\nAB_MCP = [\"a\"]  # the modules\n\nAB_TRIVY = true\nGRAFANA_URL = 'x#y' # note\n"},
		{"module string", Edit{Key: "GRAFANA_URL", Value: `a"b`},
			"# mine\nAB_MCP = [\"a\"]  # the modules\n\n#AB_TRIVY = false\nGRAFANA_URL = \"a\\\"b\" # note\n"},
		{"unset", Edit{Key: "AB_MCP", Unset: true},
			"# mine\n#AB_MCP = [\"a\"]  # the modules\n\n#AB_TRIVY = false\nGRAFANA_URL = 'x#y' # note\n"},
		{"new key at the end", Edit{Key: "AB_UPDATE_EVERY", Value: "7"},
			file + "AB_UPDATE_EVERY = 7\n"},
		{"module list", Edit{Key: "GH_TOOLSETS", Value: "repos,issues", Lists: []string{"GH_TOOLSETS"}},
			file + "GH_TOOLSETS = [\"repos\", \"issues\"]\n"},
		{"bool 0 unsets", Edit{Key: "AB_TRIVY", Value: "0"}, ""},
		{"bool 0 true when unset", Edit{Key: "AB_CHECK_UPDATES", Value: "0", TrueWhenUnset: []string{"AB_CHECK_UPDATES"}},
			file + "AB_CHECK_UPDATES = false\n"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, changed, err := setLineFile(t, file, c.edit)
			if err != nil {
				t.Fatal(err)
			}
			if changed != (c.want != "") || got != c.want {
				t.Errorf("changed %v, got:\n%s\nwant:\n%s", changed, got, c.want)
			}
		})
	}
}

func TestSetLineRefuses(t *testing.T) {
	cases := []struct {
		name, file string
		edit       Edit
		want       string
	}{
		{"int", "", Edit{Key: "AB_UPDATE_EVERY", Value: "x"}, "error: AB_UPDATE_EVERY: 'x' is not a whole number"},
		{"bool", "", Edit{Key: "AB_TRIVY", Value: "yes"}, "error: AB_TRIVY: 'yes' is not 1 or 0"},
		{"more than one line", "AB_MCP = [\n  \"a\",\n]\n", Edit{Key: "AB_MCP", Value: "b"},
			"error: config.toml:1: the value of AB_MCP is on more than one line (to line 3). Change it in the file."},
		{"a file with errors", "\"AB_MCP\" = []\n", Edit{Key: "AB_MCP", Value: "b"}, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, _, err := setLineFile(t, c.file, c.edit)
			var r *Refused
			if c.want == "" {
				if err == nil {
					t.Fatal("no error")
				}
				return
			}
			if !errors.As(err, &r) || r.Message != c.want {
				t.Fatalf("got %v, want %q", err, c.want)
			}
		})
	}
}

// The line numbers of the reader must be in the file. A file that got
// shorter gives an error, not a panic.
func TestSetLineLinesOutsideTheFile(t *testing.T) {
	schema, err := parse([]byte("[AB_MCP]\ntype = \"list\"\n"))
	if err != nil {
		t.Fatal(err)
	}
	lines := map[string][2]int{"AB_MCP": {3, 3}}
	_, _, err = setLine(schema, "config.toml", []byte("# short\n"), lines, Edit{Key: "AB_MCP", Value: "a"})
	var r *Refused
	if err == nil || errors.As(err, &r) {
		t.Fatalf("got %v, want a failure", err)
	}
}
