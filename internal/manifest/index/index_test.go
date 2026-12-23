package index

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"testing"
	"time"

	"github.com/kuza/agentbox/internal/manifest"
)

var root = filepath.Join("..", "..", "..")

func loadShared(t *testing.T, dir string) *manifest.Module {
	t.Helper()
	m, err := manifest.Load(os.DirFS(dir), manifest.Source{
		Name: filepath.Base(dir), Origin: manifest.Shared, Dir: dir, SchemaDir: filepath.Join(root, "lib", "toml-schema"),
	})
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// Encode gives the bytes of each mcp/<name>/module.index in git
// (release.sh --index).
func TestEncodeIsTheIndexOfTheRelease(t *testing.T) {
	files, err := filepath.Glob(filepath.Join(root, "mcp", "*", "module.index"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no module.index: %v", err)
	}
	for _, f := range files {
		want, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		if got := Encode(loadShared(t, filepath.Dir(f)), nil); !bytes.Equal(got, want) {
			t.Errorf("%s:\ngot  %q\nwant %q", f, got, want)
		}
	}
}

func TestRead(t *testing.T) {
	for _, c := range []struct {
		in      string
		fields  []string
		damaged bool
	}{
		{"", nil, false},
		{"a\x001\x00", []string{"a", "1"}, false},
		{"a\x001", []string{"a", "1"}, true},
		{"a\x001\x00b\x00", []string{"a", "1"}, true},
		{"\x00v\x00", []string{"", "v"}, true},
		{"a\x00\x00", []string{"a", ""}, false},
	} {
		fields, damaged := Read([]byte(c.in))
		if !slices.Equal(fields, c.fields) || damaged != c.damaged {
			t.Errorf("%q: got %q %v, want %q %v", c.in, fields, damaged, c.fields, c.damaged)
		}
	}
}

// List splits only at a space, a tab and a new line, as the read -a of
// bash.
func TestList(t *testing.T) {
	if got, want := List(" a\tb\nc\rd\u00a0e "), []string{"a", "b", "c\rd\u00a0e"}; !slices.Equal(got, want) {
		t.Errorf("got %q, want %q", got, want)
	}
	if got, want := Names([]string{"b", "", "a", "b"}), "a b"; got != want {
		t.Errorf("Names: got %q, want %q", got, want)
	}
}

// Add keeps the pairs that it does not know and a file that is current.
func TestAdd(t *testing.T) {
	dir := t.TempDir()
	f, lock := filepath.Join(dir, "modules", "ix"), filepath.Join(dir, "modules.lock")
	if err := Add(f, lock, []string{"ix_b", "ix_a"}); err != nil {
		t.Fatal(err)
	}
	if got, want := read(t, f), "index.format\x001\x00secrets.for_each\x00ix_a ix_b\x00"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	if err := os.WriteFile(f, []byte("x\x00y\x00secrets.for_each\x00ix_a\x00"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := Add(f, lock, []string{"ix_c"}); err != nil {
		t.Fatal(err)
	}
	if got, want := read(t, f), "index.format\x001\x00x\x00y\x00secrets.for_each\x00ix_a ix_c\x00"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	info, _ := os.Stat(f)
	if err := Add(f, lock, []string{"ix_a"}); err != nil {
		t.Fatal(err)
	}
	if after, _ := os.Stat(f); !os.SameFile(info, after) {
		t.Errorf("a current file got a write")
	}
}

func read(t *testing.T, f string) string {
	t.Helper()
	data, err := os.ReadFile(f)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// Save and Add write under the lock file: while another process holds the
// lock, they wait. Thus two starts at the same time cannot lose a name.
func TestWriteWaitsForTheLock(t *testing.T) {
	dir := t.TempDir()
	f, lock := filepath.Join(dir, "modules", "ix"), filepath.Join(dir, "modules.lock")
	l, err := os.OpenFile(lock, os.O_WRONLY|os.O_CREATE, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	if err := syscall.Flock(int(l.Fd()), syscall.LOCK_EX); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- Add(f, lock, []string{"ix_a"}) }()
	select {
	case err := <-done:
		t.Fatalf("Add did not wait for the lock: %v", err)
	case <-time.After(300 * time.Millisecond):
	}
	if _, err := os.Stat(f); err == nil {
		t.Fatal("Add wrote the file while another process held the lock")
	}
	if err := syscall.Flock(int(l.Fd()), syscall.LOCK_UN); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if got, want := read(t, f), "index.format\x001\x00secrets.for_each\x00ix_a\x00"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}
