package manifesttest

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestGoldenCases runs each case of tests/manifest without an mcp.sh, and
// compares the dump with go-expected, expected or expected.err. The cases
// with an mcp.sh stay on the bash runner. The directory of the Module has
// module.toml and the links of the file links, as in the bash runner.
func TestGoldenCases(t *testing.T) {
	root := filepath.Join("..", "..", "..", "tests", "manifest")
	dirs, err := filepath.Glob(filepath.Join(root, "*", "context"))
	if err != nil || len(dirs) == 0 {
		t.Fatalf("no cases in %s: %v", root, err)
	}
	ran := 0
	for _, ctx := range dirs {
		dir := filepath.Dir(ctx)
		if _, err := os.Stat(filepath.Join(dir, "mcp.sh")); err == nil {
			continue
		}
		ran++
		t.Run(filepath.Base(dir), func(t *testing.T) {
			want, err := os.ReadFile(filepath.Join(dir, "go-expected"))
			if os.IsNotExist(err) {
				want, err = os.ReadFile(filepath.Join(dir, "expected"))
			}
			if os.IsNotExist(err) {
				want, err = os.ReadFile(filepath.Join(dir, "expected.err"))
			}
			if err != nil {
				t.Fatal(err)
			}
			mod := moduleDir(t, dir)
			got, err := Run(Case{Dir: dir, ModuleDir: mod, SchemaDir: filepath.Join("..", "..", "..", "lib", "toml-schema"), ConfigFile: "config.toml"})
			if err != nil {
				t.Fatal(err)
			}
			if got.Dump != string(want) {
				t.Errorf("got\n%s\nwant\n%s", got.Dump, want)
			}
		})
	}
	if ran < 100 {
		t.Fatalf("%d cases ran, want 100 or more", ran)
	}
}

// moduleDir makes the directory of the Module of the case dir: its
// module.toml, and a link for each line "<name> <target>" of the file
// links.
func moduleDir(t *testing.T, dir string) string {
	t.Helper()
	mod := t.TempDir()
	data, err := os.ReadFile(filepath.Join(dir, "module.toml"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(mod, "module.toml"), data, 0o644); err != nil {
		t.Fatal(err)
	}
	links, err := os.ReadFile(filepath.Join(dir, "links"))
	if os.IsNotExist(err) {
		return mod
	} else if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(strings.TrimSpace(string(links)), "\n") {
		name, target, _ := strings.Cut(line, " ")
		if err := os.Symlink(target, filepath.Join(mod, name)); err != nil {
			t.Fatal(err)
		}
	}
	return mod
}
