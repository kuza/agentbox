package stopsignal

import (
	"os"
	"os/signal"
	"syscall"
	"testing"
	"time"
)

// An ignored signal stays ignored: Notify does not take it, and after
// signal.Stop it is still ignored.
func TestIgnoredStaysIgnored(t *testing.T) {
	signal.Ignore(syscall.SIGUSR1)
	defer signal.Reset(syscall.SIGUSR1)
	if got := Caught(syscall.SIGUSR1, syscall.SIGUSR2); len(got) != 1 || got[0] != syscall.SIGUSR2 {
		t.Fatalf("Caught = %v, want only SIGUSR2", got)
	}
	ch := make(chan os.Signal, 1)
	if Notify(ch, syscall.SIGUSR1) {
		t.Fatal("Notify took an ignored signal")
	}
	signal.Stop(ch)
	if !signal.Ignored(syscall.SIGUSR1) {
		t.Fatal("SIGUSR1 is no longer ignored")
	}
	// The process lives on: the signal stays ignored.
	if err := syscall.Kill(os.Getpid(), syscall.SIGUSR1); err != nil {
		t.Fatal(err)
	}
	select {
	case s := <-ch:
		t.Fatalf("ch got %v", s)
	case <-time.After(100 * time.Millisecond):
	}
}

// A signal that the process does not ignore goes to ch.
func TestNotify(t *testing.T) {
	ch := make(chan os.Signal, 1)
	if !Notify(ch, syscall.SIGUSR2) {
		t.Fatal("Notify took nothing")
	}
	defer signal.Stop(ch)
	if err := syscall.Kill(os.Getpid(), syscall.SIGUSR2); err != nil {
		t.Fatal(err)
	}
	select {
	case <-ch:
	case <-time.After(2 * time.Second):
		t.Fatal("no signal")
	}
}
