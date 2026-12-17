package skills

import (
	"os"
	"path/filepath"
	"testing"
)

// The sync runs through "agentbox sync-skills" in tests/run.sh. These
// tests are a help for the work on this package.

func TestPrefixSkill(t *testing.T) {
	for in, want := range map[string]string{
		"---\nname: tdd\nx: 1\n---\nbody":   "---\nname: acme-tdd\nx: 1\n---\n\nNOTE\nbody\n",
		"--- \r\nname: tdd\n---\r\n":        "--- \r\nname: acme-tdd\n---\r\n\nNOTE\n",
		"text\nname: tdd\n---\n":            "text\nname: tdd\n---\n",
		"":                                  "",
		"\n":                                "\n",
		"---\nname: tdd\n---\nname: body\n": "---\nname: acme-tdd\n---\n\nNOTE\nname: body\n",
	} {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "SKILL.md"), []byte(in), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := prefixSkill(dir, "acme-tdd", "NOTE"); err != nil {
			t.Fatal(err)
		}
		got, _ := os.ReadFile(filepath.Join(dir, "SKILL.md"))
		if string(got) != want {
			t.Errorf("prefixSkill(%q) = %q, want %q", in, got, want)
		}
	}
}
