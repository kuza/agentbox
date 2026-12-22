package main

import (
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/kuza/agentbox/internal/gitsource"
)

// internalGitSync runs the sync of the Modules from git
// (internal/gitsource), for mcp_git_sync (lib/mcp-git.sh):
//
//	agentbox internal git-sync <script dir> <home dir> <removed file> sync
//	agentbox internal git-sync <script dir> <home dir> <removed file> now
//
// sync is the sync of a start, and now the sync of a manual run of
// check-updates.sh. The item "a" of agentbox setup runs the sync of one
// Module in its own process (setup.go).
// The environment gives AB_MCP, AB_CHECK_UPDATES, AB_UPDATE_EVERY,
// AB_UPGRADE and AB_WARNINGS_FILE of the bash start. The command writes
// the names that the removal removed with a warning into <removed file>,
// one on each line. Exit 0: the sync ended; a failure gave a warning.
// Exit 129, 130 or 143: a signal stopped the sync. The bash caller
// writes "agentbox: stopped".
func internalGitSync(args []string, stdout, stderr io.Writer) int {
	const usage = "agentbox internal git-sync: usage: git-sync <script dir> <home dir> <removed file> sync|now\n"
	if len(args) != 4 {
		fmt.Fprint(stderr, usage)
		return 2
	}
	mode := args[3]
	if mode != "sync" && mode != "now" {
		fmt.Fprint(stderr, usage)
		return 2
	}
	s := gitsource.New(args[1], args[0], stdout, stderr)
	s.ABMCP = os.Getenv("AB_MCP")
	s.CheckUpdates = os.Getenv("AB_CHECK_UPDATES")
	s.UpdateEvery = os.Getenv("AB_UPDATE_EVERY")
	s.Upgrade = os.Getenv("AB_UPGRADE")
	s.Warner.File = os.Getenv("AB_WARNINGS_FILE")
	stop := s.Watch()
	switch mode {
	case "sync":
		s.Run()
	case "now":
		s.Now = true
		s.Run()
	}
	stop()
	if len(s.Removed) > 0 {
		if err := os.WriteFile(args[2], []byte(strings.Join(s.Removed, "\n")+"\n"), 0o600); err != nil {
			fmt.Fprintf(stderr, "agentbox internal git-sync: %v\n", err)
		}
	}
	return s.Signal()
}
