package release

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

// children runs the programs of a command (curl, ssh-keygen, tar). On
// SIGINT, SIGTERM or SIGHUP, it stops the program that runs, waits for
// it, removes the temporary directory and exits, as the EXIT trap of the
// bash code did after the foreground program.
type children struct {
	ctx    context.Context
	cancel context.CancelFunc
	// mu is held while a program runs.
	mu sync.Mutex
}

func newChildren() *children {
	ctx, cancel := context.WithCancel(context.Background())
	return &children{ctx: ctx, cancel: cancel}
}

// command makes a program that gets SIGTERM when a signal stops the
// command, and SIGKILL if it still runs 10 seconds later.
func (c *children) command(name string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(c.ctx, name, args...)
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 10 * time.Second
	return cmd
}

// run runs the program and waits for it. After a signal, it does not
// return: the signal handler exits.
func (c *children) run(cmd *exec.Cmd) error {
	c.mu.Lock()
	err := cmd.Run()
	stopped := c.ctx.Err() != nil
	c.mu.Unlock()
	if stopped {
		select {}
	}
	return err
}

// output runs the program, and gives its stdout.
func (c *children) output(cmd *exec.Cmd) ([]byte, error) {
	var out bytes.Buffer
	cmd.Stdout = &out
	err := c.run(cmd)
	return out.Bytes(), err
}

// removeOnSignal removes dir and exits with 128 + the number of the
// signal, when the command gets SIGINT, SIGTERM or SIGHUP. First it stops
// the program that runs and waits for it. A signal that the caller
// ignored stays ignored. The function that it gives stops this.
func (c *children) removeOnSignal(dir string) func() {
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
			os.RemoveAll(dir)
			os.Exit(128 + int(s.(syscall.Signal)))
		case <-done:
		}
	}()
	return func() {
		signal.Stop(ch)
		close(done)
	}
}
