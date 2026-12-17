package sources

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// The rules run through the start and "agentbox sync-skills" in
// tests/run.sh. These tests are a help for the work on this package.

func TestRepoSlug(t *testing.T) {
	for url, want := range map[string]string{
		"https://github.com/Acme/skills":      "Acme__skills",
		"https://github.com/acme/skills.git/": "acme__skills",
		"git@github.com:acme/skills.git":      "acme__skills",
		"/srv/git/acme/skills//":              "acme__skills",
		"skills":                              "skills",
	} {
		if got := RepoSlug(url); got != want {
			t.Errorf("RepoSlug(%q) = %q, want %q", url, got, want)
		}
	}
}

func TestSortedList(t *testing.T) {
	if got := SortedList("tdd review, a-b,,ab"); got != "a-b,ab,review,tdd" {
		t.Errorf("SortedList = %q", got)
	}
	if got := SortedList(""); got != "" {
		t.Errorf("SortedList of nothing = %q", got)
	}
}

func TestSubdir(t *testing.T) {
	for value, want := range map[string]string{"": "", ".": "", "/eng//x/": "eng/x", "eng/./x": "eng/x"} {
		got, err := Subdir(value, "S")
		if err != nil || got != want {
			t.Errorf("Subdir(%q) = %q, %v; want %q", value, got, err, want)
		}
	}
	for value, msg := range map[string]string{
		"/":     "error: S '/' must be a plain path in the repository",
		"a b":   "error: S 'a b' must be a plain path in the repository",
		"a/../": "error: S 'a/../' must not have a '..' part",
	} {
		if _, err := Subdir(value, "S"); err == nil || err.Error() != msg {
			t.Errorf("Subdir(%q): %v, want %q", value, err, msg)
		}
	}
}

func TestRecordValues(t *testing.T) {
	path := filepath.Join(t.TempDir(), "rec")
	if err := os.WriteFile(path, []byte("URL=a\nSKILL=x\nURL=b\x00\nSKILL=y\nSKILL=z"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := RecordValue(path, "URL"); got != "b" {
		t.Errorf("RecordValue = %q, want the last value", got)
	}
	if got := RecordValue(path, "SKILL"); got != "z" {
		t.Errorf("RecordValue of a last line with no newline = %q", got)
	}
	if got := RecordValues(path, "SKILL"); !reflect.DeepEqual(got, []string{"x", "y"}) {
		t.Errorf("RecordValues = %q: a last line with no newline does not count", got)
	}
	if got := RecordValue(filepath.Join(t.TempDir(), "none"), "URL"); got != "" {
		t.Errorf("RecordValue of no file = %q", got)
	}
}

func TestFindPendingAndMissing(t *testing.T) {
	mine, shared := t.TempDir(), t.TempDir()
	for _, p := range []string{mine + "/old.conf", shared + "/old.toml", shared + "/a.toml", mine + "/done.conf"} {
		if err := os.WriteFile(p, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	f := &Finder{Listed: map[string]string{mine + "/done.conf": "converted"}}
	if p, r := f.Find("old", mine, shared); r != Pending || p != mine+"/old.conf" {
		t.Errorf("Find(old) = %q, %d: your old file is not converted", p, r)
	}
	if p, r := f.Find("a", mine, shared); r != Found || p != shared+"/a.toml" {
		t.Errorf("Find(a) = %q, %d", p, r)
	}
	if _, r := f.Find("done", mine, shared); r != Missing {
		t.Errorf("Find(done) = %d, want Missing", r)
	}
}
