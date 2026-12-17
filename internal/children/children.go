// Package children runs the programs of a Go command of agentbox (curl,
// tar, git, npm, cp). On SIGINT, SIGTERM or SIGHUP, it stops the program
// that runs, waits for it, removes the temporary paths, and then dies by
// the same signal, as the bash code did.
package children

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"os/signal"
	"slices"
	"sync"
	"syscall"
	"time"
)

// Children runs programs and removes temporary paths on a signal.
type Children struct {
	ctx    context.Context
	cancel context.CancelFunc
	// mu is held while a program runs, and for each change of paths.
	mu    sync.Mutex
	paths []string
}

// New gives a Children with no temporary paths.
func New() *Children {
	ctx, cancel := context.WithCancel(context.Background())
	return &Children{ctx: ctx, cancel: cancel}
}

// Command makes a program that gets SIGTERM when a signal stops the
// command, and SIGKILL if it still runs 10 seconds later.
func (c *Children) Command(name string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(c.ctx, name, args...)
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 10 * time.Second
	return cmd
}

// Run runs the program and waits for it. After a signal, it does not
// return: the signal handler exits.
func (c *Children) Run(cmd *exec.Cmd) error {
	c.mu.Lock()
	err := cmd.Run()
	stopped := c.ctx.Err() != nil
	c.mu.Unlock()
	if stopped {
		select {}
	}
	// Ctrl-C sends SIGINT to the whole process group: the program can die
	// before the signal handler of OnSignal starts. Then wait for the
	// handler, which removes the paths and kills this process. If no
	// signal comes in one second, continue as before.
	if diedBySignal(err) {
		select {
		case <-c.ctx.Done():
			select {}
		case <-time.After(time.Second):
		}
	}
	return err
}

// diedBySignal is true when err shows that the program died by SIGINT,
// SIGTERM or SIGHUP.
func diedBySignal(err error) bool {
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		return false
	}
	ws, ok := exit.Sys().(syscall.WaitStatus)
	if !ok || !ws.Signaled() {
		return false
	}
	switch ws.Signal() {
	case syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP:
		return true
	}
	return false
}

// Output runs the program, and gives its stdout.
func (c *Children) Output(cmd *exec.Cmd) ([]byte, error) {
	var out bytes.Buffer
	cmd.Stdout = &out
	err := c.Run(cmd)
	return out.Bytes(), err
}

// CleanOnSignal adds path to the paths that a signal removes. It does not
// remove path now.
func (c *Children) CleanOnSignal(path string) {
	c.mu.Lock()
	c.paths = append(c.paths, path)
	c.mu.Unlock()
}

// NoCleanOnSignal takes path out of the paths that a signal removes.
func (c *Children) NoCleanOnSignal(path string) {
	c.mu.Lock()
	c.paths = slices.DeleteFunc(c.paths, func(p string) bool { return p == path })
	c.mu.Unlock()
}

// RemoveOnSignal removes dir and dies by the signal, when the command gets
// SIGINT, SIGTERM or SIGHUP. See OnSignal.
func (c *Children) RemoveOnSignal(dir string) func() {
	c.CleanOnSignal(dir)
	return c.OnSignal()
}

// OnSignal removes each path of CleanOnSignal and dies by the signal, when
// the command gets SIGINT, SIGTERM or SIGHUP. First it stops the program
// that runs and waits for it. Then it sends the same signal to itself
// with the default action. If the process still lives one second later,
// it exits with 128 + the number of the signal. A signal that the caller
// ignored stays ignored. The function that it gives stops this.
func (c *Children) OnSignal() func() {
	var sigs []os.Signal
	for _, s := range []os.Signal{syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP} {
		if !signal.Ignored(s) {
			sigs = append(sigs, s)
		}
	}
	if len(sigs) == 0 {
		return func() {}
	}
	ch := make(chan os.Signal, 1)
	done := make(chan struct{})
	signal.Notify(ch, sigs...)
	go func() {
		select {
		case s := <-ch:
			c.cancel()
			c.mu.Lock()
			for _, p := range c.paths {
				os.RemoveAll(p)
			}
			// The caller must see a death by the signal: bash stops a
			// script on SIGINT only when its child died by SIGINT.
			sig := s.(syscall.Signal)
			signal.Reset(sig)
			_ = syscall.Kill(os.Getpid(), sig)
			time.Sleep(time.Second)
			os.Exit(128 + int(sig))
		case <-done:
		}
	}()
	return func() {
		signal.Stop(ch)
		close(done)
	}
}
