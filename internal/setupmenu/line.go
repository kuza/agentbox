package setupmenu

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"unsafe"

	"github.com/kuza/agentbox/internal/stopsignal"
)

// The line view: the text of the sections, one line for each entry, and
// the questions as prompts on a line. It reads the replies one line at a
// time. It works with piped input too.

// WriteSections writes the lines of the sections, each section with its
// header.
func WriteSections(w io.Writer, m *Model) error {
	var b strings.Builder
	section := ""
	for _, it := range m.Items() {
		if it.Section != section {
			section = it.Section
			b.WriteString(section + "\n")
		}
		// %-14s of bash pads with bytes, fmt pads with characters.
		name := it.Name
		if len(name) < 14 {
			name += strings.Repeat(" ", 14-len(name))
		}
		fmt.Fprintf(&b, "%3d %s %s %s\n", it.Number, it.Mark, name, it.Text)
	}
	_, err := io.WriteString(w, b.String())
	return err
}

// LineReader gives the replies, one line at a time. ok false: the input
// ended before the end of a line.
type LineReader interface {
	ReadLine() (line string, ok bool)
}

// RunAct acts on the entry n with the command cmd (Model.Act), and asks
// each question in w until the focus is back on the menu. An end of the
// input ends the question with no change.
func RunAct(m *Model, n, cmd string, in LineReader, w io.Writer) error {
	if err := writeLines(w, m.Act(n, cmd)); err != nil {
		return err
	}
	for {
		if _, ok := m.Focus(); !ok {
			return nil
		}
		if _, err := io.WriteString(w, m.Prompt()); err != nil {
			return err
		}
		reply, ok := in.ReadLine()
		if !ok {
			m.Cancel()
			return nil
		}
		if err := writeLines(w, m.Answer(reply)); err != nil {
			return err
		}
	}
}

func writeLines(w io.Writer, lines []string) error {
	for _, l := range lines {
		if _, err := io.WriteString(w, l+"\n"); err != nil {
			return err
		}
	}
	return nil
}

// FDReader reads lines from a file descriptor one byte at a time, as read
// -r of bash. Thus the rest of the input stays for the programs that the
// menu starts. NUL bytes go.
type FDReader struct {
	FD int
}

// ReadLine reads one line, with no newline.
func (r FDReader) ReadLine() (string, bool) {
	var line []byte
	var buf [1]byte
	for {
		n, err := syscall.Read(r.FD, buf[:])
		switch {
		case n == 1 && buf[0] == '\n':
			return string(line), true
		case n == 1:
			if buf[0] != 0 {
				line = append(line, buf[0])
			}
		case errors.Is(err, syscall.EINTR):
		case errors.Is(err, syscall.EAGAIN):
			// A file descriptor with O_NONBLOCK: wait for input.
			var fds syscall.FdSet
			fds.Bits[r.FD/64] |= 1 << (uint(r.FD) % 64)
			_, _ = syscall.Select(r.FD+1, &fds, nil, nil, nil)
		default:
			return string(line), false
		}
	}
}

// HiddenReader reads a line with no echo at a terminal, as read -s of
// bash. The menu reads a Secret with it.
type HiddenReader interface {
	// ReadHidden writes prompt to w, and reads one line.
	ReadHidden(prompt string, w io.Writer) (line string, ok bool)
}

// ReadHidden reads one line with the echo of the terminal off. It turns
// the echo off first, and then writes the prompt, as read -s -p of bash:
// a reply that comes at once after the prompt does not show. When the
// file descriptor is not a terminal, it writes the prompt and reads with
// ReadLine. A stop signal during the read puts the echo back on, and then
// stops the program as before. A signal that the process ignores stays
// ignored (stopsignal).
func (r FDReader) ReadHidden(prompt string, w io.Writer) (string, bool) {
	var old syscall.Termios
	if ioctl(r.FD, syscall.TCGETS, &old) != nil {
		io.WriteString(w, prompt)
		return r.ReadLine()
	}
	// The handler comes first: a signal must find the echo to put back.
	stop := make(chan os.Signal, 1)
	done := make(chan struct{})
	stopsignal.Notify(stop, stopsignal.All...)
	go func() {
		select {
		case sig := <-stop:
			_ = ioctl(r.FD, syscall.TCSETS, &old)
			signal.Reset(sig)
			_ = syscall.Kill(syscall.Getpid(), sig.(syscall.Signal))
		case <-done:
		}
	}()
	defer func() {
		signal.Stop(stop)
		close(done)
		_ = ioctl(r.FD, syscall.TCSETS, &old)
	}()
	quiet := old
	quiet.Lflag &^= syscall.ECHO
	// When the terminal refuses the change, the read still works.
	_ = ioctl(r.FD, syscall.TCSETS, &quiet)
	io.WriteString(w, prompt)
	return r.ReadLine()
}

func ioctl(fd int, req uintptr, t *syscall.Termios) error {
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), req, uintptr(unsafe.Pointer(t))); errno != 0 {
		return errno
	}
	return nil
}
