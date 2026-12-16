package settings

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// The Settings run through settings_load (lib/config.sh) in tests/run.sh.
// These tests are a help for the work on this package.

var schema = filepath.Join("..", "..", "lib", "toml-schema", "config.toml")

func file(t *testing.T, text string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "config.toml")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestLoadPlacesAndEnvironment(t *testing.T) {
	path := file(t, "AB_MCP = [\"a\", \"b\"]\nAB_TRIVY = true\nAB_UPDATE_EVERY = 60\nTYPO = 1\nGITMOD_X__A = 'q'\nQUIET = 2\n")
	res, err := Load(Request{
		Schema: schema, File: path, Warn: true,
		Keys:  []string{"AB_MCP", "AB_TRIVY", "AB_UPDATE_EVERY", "AB_EGRESS", "AB_SKILLS"},
		Quiet: []string{"QUIET", "GITMOD_X__*"},
		Set:   map[string]string{"AB_TRIVY": "0", "AB_EGRESS": " x,y\nz ", "AB_SKILLS": ""},
	})
	if err != nil {
		t.Fatal(err)
	}
	want := []Value{
		{"AB_MCP", "a b", path + ":1"},
		{"AB_TRIVY", "0", Environment},
		{"AB_UPDATE_EVERY", "60", path + ":3"},
		{"AB_EGRESS", "x y z", ""},
	}
	if !reflect.DeepEqual(res.Values, want) {
		t.Errorf("values %q, want %q", res.Values, want)
	}
	if w := []string{path + ":4: unknown key 'TYPO', ignored (unknown-key)"}; !reflect.DeepEqual(res.Warnings, w) {
		t.Errorf("warnings %q, want %q", res.Warnings, w)
	}
}

func TestLoadNoFileSplitsLists(t *testing.T) {
	res, err := Load(Request{Schema: schema, Keys: []string{"AB_MCP", "AB_GO_VERSION"},
		Set: map[string]string{"AB_MCP": "a\r\nb,,c", "AB_GO_VERSION": "1 2"}})
	if err != nil {
		t.Fatal(err)
	}
	if want := []Value{{"AB_MCP", "a b c", ""}}; !reflect.DeepEqual(res.Values, want) {
		t.Errorf("values %q, want %q", res.Values, want)
	}
}

func TestLoadBadFile(t *testing.T) {
	path := file(t, "AB_UPDATE_EVERY = 'x'\n")
	_, err := Load(Request{Schema: schema, File: path, Keys: []string{"AB_UPDATE_EVERY"}})
	var bad *BadFile
	if !errors.As(err, &bad) || len(bad.Messages) != 1 || bad.Messages[0] != path+":1: 'AB_UPDATE_EVERY' must be an integer (type)" {
		t.Fatalf("got %v", err)
	}
	_, err = Load(Request{Schema: schema, File: path + ".none"})
	if !errors.As(err, &bad) || bad.Messages[0] != "error: cannot read "+path+".none" {
		t.Fatalf("got %v", err)
	}
}
