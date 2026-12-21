package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestRunInternalUnknownCommandFails(t *testing.T) {
	var out, errOut bytes.Buffer
	if rc := runInternal([]string{"nosuch"}, &out, &errOut); rc != 2 {
		t.Fatalf("exit status %d, want 2", rc)
	}
	if !strings.Contains(errOut.String(), "unknown command 'nosuch'") {
		t.Fatalf("stderr %q lacks the name", errOut.String())
	}
	if out.Len() != 0 {
		t.Fatalf("stdout %q, want nothing", out.String())
	}
}

func TestRunInternalNoCommandFails(t *testing.T) {
	var out, errOut bytes.Buffer
	if rc := runInternal(nil, &out, &errOut); rc != 2 {
		t.Fatalf("exit status %d, want 2", rc)
	}
	if !strings.Contains(errOut.String(), "the commands are: binary, convert-old-files, echo, egress-conf, egress-hosts, git-sync, manifest-case, manifest-load, module-index, pi-extensions-sources, settings-read, setup-menu, skills-sources, toml-convert, toml-read, toml-set") {
		t.Fatalf("stderr %q lacks the list of commands", errOut.String())
	}
}

func TestRunInternalEcho(t *testing.T) {
	var out, errOut bytes.Buffer
	if rc := runInternal([]string{"echo", "a", "", "b c"}, &out, &errOut); rc != 0 {
		t.Fatalf("exit status %d, stderr %q", rc, errOut.String())
	}
	if got, want := out.String(), "a\x00\x00b c\x00"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}
