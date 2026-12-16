package release

import (
	"os"
	"path/filepath"
	"testing"
)

// Update and rollback run through the agentbox command in tests/run.sh
// (test_release_*, also with a bash release of v0.6.0). These tests are a
// help for the work on this package.

func TestNewer(t *testing.T) {
	cases := []struct {
		a, b string
		want bool
	}{
		{"v1.0.1", "v1.0.0", true},
		{"v1.0.0", "v1.0.1", false},
		{"v1.0.0", "v1.0.0", false},
		{"v1.10.0", "v1.9.9", true},
		{"v2.0.0", "v1.99.99", true},
		{"v1.0.0", "dev", false},
		{"dev", "v1.0.0", true},
	}
	for _, c := range cases {
		if got := Newer(c.a, c.b); got != c.want {
			t.Errorf("Newer(%q, %q) = %v, want %v", c.a, c.b, got, c.want)
		}
	}
}

func TestNotesSince(t *testing.T) {
	changelog := "# Changelog\n\n## v1.1.0 (2026-11-01)\r\n\n- a\n\n## v1.2.0\n\n- b\n\n" +
		"## v1.0.0\n\n- c\n\n## v1.1.0\n\n- again"
	if got, want := NotesSince(changelog, "v1.0.0", "v1.2.0"), "## v1.2.0\n\n- b\n\n## v1.1.0 (2026-11-01)\n\n- a\n\n"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	// No section in the range: the section of the new version.
	if got, want := NotesSince(changelog, "v1.2.0", "v1.0.0"), "## v1.0.0\n\n- c\n\n"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	if got := NotesSince("", "v1.0.0", "v1.1.0"); got != "" {
		t.Errorf("got %q for no changelog", got)
	}
}

func TestParseLatest(t *testing.T) {
	answer := `{"tag_name": "v1.2.3", "assets": [
		{"browser_download_url": "https://x/agentbox-v1.2.3.tar.gz.sig"},
		{"browser_download_url": "https://x/agentbox-v1.2.3.tar.gz"}]}`
	l, ok := parseLatest([]byte(answer))
	if !ok || l.Tag != "v1.2.3" || l.TarURL != "https://x/agentbox-v1.2.3.tar.gz" || l.SigURL != "https://x/agentbox-v1.2.3.tar.gz.sig" {
		t.Errorf("got %+v, %v", l, ok)
	}
	for _, bad := range []string{`{"tag_name": "v1.2.3", "assets": []}`, `{"tag_name": "latest"}`, `not json`} {
		if _, ok := parseLatest([]byte(bad)); ok {
			t.Errorf("%s: accepted", bad)
		}
	}
}

func TestPlaceIsReadOnly(t *testing.T) {
	dir := t.TempDir()
	tree := filepath.Join(dir, "tree")
	for _, p := range []string{"bin", ".git/objects"} {
		if err := os.MkdirAll(filepath.Join(tree, p), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(tree, "bin", "tool"), []byte("x"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("bin/tool", filepath.Join(tree, "link")); err != nil {
		t.Fatal(err)
	}
	e := &Env{InstallDir: filepath.Join(dir, "install")}
	// Two times: the second replaces the read-only first.
	for range 2 {
		if err := e.Place(tree, "v1.0.0"); err != nil {
			t.Fatal(err)
		}
	}
	dst := filepath.Join(e.InstallDir, "versions", "v1.0.0")
	if _, err := os.Lstat(filepath.Join(dst, ".git")); err == nil {
		t.Error(".git was copied")
	}
	if target, err := os.Readlink(filepath.Join(dst, "link")); err != nil || target != "bin/tool" {
		t.Errorf("link: %q, %v", target, err)
	}
	err := filepath.WalkDir(dst, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := os.Lstat(path)
		if err != nil {
			return err
		}
		if info.Mode()&os.ModeSymlink == 0 && info.Mode().Perm()&0o222 != 0 {
			t.Errorf("%s: mode %v has a write bit", path, info.Mode())
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := removeTree(e.InstallDir); err != nil {
		t.Fatal(err)
	}
}
