// Package records writes the record stream that the bash scripts read.
//
// Each field ends with a NUL byte. A record is a fixed number of fields,
// which the reader knows. The TOML reader (internal/toml, agentbox internal
// toml-read) writes this form. The bash function internal_records
// (lib/internal.sh) reads it.
package records

import (
	"bufio"
	"fmt"
	"io"
	"strings"
)

// Writer writes records to an io.Writer through a buffer. Call Flush at
// the end.
type Writer struct {
	w *bufio.Writer
}

// NewWriter returns a Writer that writes to w.
func NewWriter(w io.Writer) *Writer {
	return &Writer{w: bufio.NewWriter(w)}
}

// Record writes one record. A field with a NUL byte is an error, and then
// Record writes nothing.
func (w *Writer) Record(fields ...string) error {
	for i, f := range fields {
		if strings.IndexByte(f, 0) >= 0 {
			return fmt.Errorf("records: field %d has a NUL byte", i)
		}
	}
	for _, f := range fields {
		if _, err := w.w.WriteString(f); err != nil {
			return err
		}
		if err := w.w.WriteByte(0); err != nil {
			return err
		}
	}
	return nil
}

// Flush writes the buffered data to the io.Writer.
func (w *Writer) Flush() error {
	return w.w.Flush()
}
