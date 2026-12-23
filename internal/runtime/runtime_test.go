package runtime

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/kuza/agentbox/internal/children"
)

// The tests of tests/run.sh test Apply with the podman stand-in. A write of
// a copy is too short for a signal from there. Thus the write has tests here.

// half gives a part of the content, writes the line "half" to stdout, and
// then blocks.
type half struct{ sent bool }

func (h *half) Read(p []byte) (int, error) {
	if !h.sent {
		h.sent = true
		return copy(p, "part"), nil
	}
	io.WriteString(os.Stdout, "half\n")
	select {}
}

func TestSignalRemovesTheTemporaryCopy(t *testing.T) {
	const env = "AGENTBOX_TEST_WRITE_DIR"
	if dir := os.Getenv(env); dir != "" {
		// The process that gets the signal.
		a := &apply{Runtime: &Runtime{Kids: children.New()}}
		defer a.Kids.OnSignal()()
		t.Fatal(a.write(dir, "x.conf", &half{}))
	}
	dir := t.TempDir()
	cmd := exec.Command(os.Args[0], "-test.run=^TestSignalRemovesTheTemporaryCopy$")
	cmd.Env = append(os.Environ(), env+"="+dir)
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer cmd.Process.Kill()
	if _, err := io.ReadFull(out, make([]byte, len("half\n"))); err != nil {
		t.Fatal(err)
	}
	if files, _ := filepath.Glob(filepath.Join(dir, "x.conf.*")); len(files) != 1 {
		t.Fatalf("temporary copies before the signal: %q, want one", files)
	}
	if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	var exit *exec.ExitError
	if err := cmd.Wait(); !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGTERM {
		t.Errorf("the process ended with %v, want a death by SIGTERM", err)
	}
	if files, _ := os.ReadDir(dir); len(files) != 0 {
		t.Errorf("files after the signal: %v", files)
	}
}

// A container that runs keeps the file that it mounted: a write makes a new
// file and does not change the old one.
func TestWriteReplacesTheFile(t *testing.T) {
	dir := t.TempDir()
	a := &apply{Runtime: &Runtime{Kids: children.New()}}
	if err := a.write(dir, "x.conf", strings.NewReader("one")); err != nil {
		t.Fatal(err)
	}
	mounted, err := os.Open(filepath.Join(dir, "x.conf"))
	if err != nil {
		t.Fatal(err)
	}
	defer mounted.Close()
	if err := a.write(dir, "x.conf", strings.NewReader("two")); err != nil {
		t.Fatal(err)
	}
	if data, _ := io.ReadAll(mounted); string(data) != "one" {
		t.Errorf("the mounted file has %q, want one", data)
	}
	if data, _ := os.ReadFile(filepath.Join(dir, "x.conf")); string(data) != "two" {
		t.Errorf("the new file has %q, want two", data)
	}
}
