package setupmenu

import (
	"errors"
	"fmt"
	"io"
	"strings"
	"syscall"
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
// -r of bash. Thus the rest of the input stays for the bash menu. NUL
// bytes go.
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
