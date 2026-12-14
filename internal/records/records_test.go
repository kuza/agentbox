package records

import (
	"bytes"
	"testing"
)

func TestRecordEndsEachFieldWithNUL(t *testing.T) {
	var b bytes.Buffer
	w := NewWriter(&b)
	if err := w.Record("value", "a b", "", "line 1\nline 2"); err != nil {
		t.Fatal(err)
	}
	if err := w.Record("x"); err != nil {
		t.Fatal(err)
	}
	if err := w.Flush(); err != nil {
		t.Fatal(err)
	}
	want := "value\x00a b\x00\x00line 1\nline 2\x00x\x00"
	if got := b.String(); got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestRecordRefusesNULInAField(t *testing.T) {
	var b bytes.Buffer
	w := NewWriter(&b)
	if err := w.Record("good", "bad\x00field"); err == nil {
		t.Fatal("no error for a NUL in a field")
	}
	if err := w.Flush(); err != nil {
		t.Fatal(err)
	}
	if b.Len() != 0 {
		t.Fatalf("wrote %q, want nothing", b.String())
	}
}
