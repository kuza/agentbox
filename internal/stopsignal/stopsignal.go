// Package stopsignal has the one rule of agentbox for the signals that
// stop a command (SIGINT, SIGTERM and SIGHUP): a handler takes only the
// signals that the process does not ignore. Thus a signal that the caller
// ignored (for example a script with a trap that ignores SIGTERM, or the
// mask of the launcher that ignoreInherited of cmd/agentbox puts back)
// stays ignored, as in bash.
//
// signal.Notify turns an ignored signal into a caught signal. After
// signal.Stop, SIGTERM then has its default action again. SIGINT and
// SIGHUP stay ignored after signal.Stop, but signal.Ignored then reports
// false for them. A later handler would then take them. Thus a caller
// that must take an ignored signal (gitsource.Sync.Watch) calls
// signal.Ignore again after the stop.
package stopsignal

import (
	"os"
	"os/signal"
	"syscall"
)

// All are the stop signals.
var All = []os.Signal{syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP}

// Caught gives the signals of sigs that the process does not ignore.
func Caught(sigs ...os.Signal) []os.Signal {
	var out []os.Signal
	for _, s := range sigs {
		if !signal.Ignored(s) {
			out = append(out, s)
		}
	}
	return out
}

// Notify sends to ch each signal of sigs that the process does not
// ignore. false: the process ignores each of them, and ch gets nothing.
func Notify(ch chan<- os.Signal, sigs ...os.Signal) bool {
	caught := Caught(sigs...)
	if len(caught) == 0 {
		return false
	}
	signal.Notify(ch, caught...)
	return true
}
