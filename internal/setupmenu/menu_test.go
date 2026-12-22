package setupmenu

import (
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/kuza/agentbox/internal/toml"
)

// ConfigKeys has the keys of CONFIG_KEYS in lib/config.sh, in the same
// order: the start reads them, and the menu names them.
func TestConfigKeysAreTheKeysOfBash(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "lib", "config.sh"))
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`(?m)^CONFIG_KEYS=\(([^)]*)\)`).FindSubmatch(data)
	if m == nil {
		t.Fatal("no CONFIG_KEYS in lib/config.sh")
	}
	if bash := strings.Fields(string(m[1])); !slices.Equal(bash, ConfigKeys) {
		t.Errorf("ConfigKeys %v, CONFIG_KEYS %v", ConfigKeys, bash)
	}
}

func TestCommandNumber(t *testing.T) {
	cases := []struct{ in, cmd, n string }{
		{"12", "", "12"}, {"e 3", "e", "3"}, {"a3", "a", "3"}, {"e  3", "", ""}, {"x 3", "", ""}, {"e", "", ""},
	}
	for _, c := range cases {
		cmd, n, ok := commandNumber(c.in)
		if cmd != c.cmd || n != c.n || ok != (c.n != "") {
			t.Errorf("commandNumber(%q) = %q %q %v", c.in, cmd, n, ok)
		}
	}
}

// configSet makes its temporary file through the temporary files of the
// save: the signal handler of the save removes it.
func TestConfigSetRegistersItsFile(t *testing.T) {
	dir := t.TempDir()
	work := filepath.Join(dir, "config.toml.1")
	if err := os.WriteFile(work, []byte("AB_SERVICES = [\"postgres\"]\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	mn := &Menu{
		paths: Paths{Places: Places{SchemaDir: filepath.Join("..", "..", "lib", "toml-schema")}, ConfigFile: filepath.Join(dir, "config.toml")},
		out:   io.Discard, errw: io.Discard, temps: &tempFiles{},
	}
	if !mn.configSet(work, toml.Edit{Key: "AB_SERVICES", Value: "redis", Name: mn.paths.ConfigFile}) {
		t.Fatal("configSet failed")
	}
	if len(mn.temps.paths) != 1 || !strings.HasPrefix(mn.temps.paths[0], work+".") {
		t.Errorf("the temporary files %v, want one file %s.*", mn.temps.paths, work)
	}
	if data, _ := os.ReadFile(work); string(data) != "AB_SERVICES = [\"redis\"]\n" {
		t.Errorf("the work copy: %q", data)
	}
}
