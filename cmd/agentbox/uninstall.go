package main

import (
	"fmt"
	"os"

	"github.com/kuza/agentbox/internal/release"
	"github.com/kuza/agentbox/internal/sources"
	"github.com/kuza/agentbox/internal/uninstall"
)

// runUninstall runs "agentbox uninstall [--yes] [--all]"
// (internal/uninstall), and gives the exit status. It does not run
// SyncAtStart, which writes files that the uninstall then removes.
func runUninstall(args []string) int {
	_, root, err := paths()
	if err != nil {
		fmt.Fprintf(os.Stderr, "agentbox: error: %v\n", err)
		return 126
	}
	// Without HOME, the paths would start at the root directory.
	if os.Getenv("HOME") == "" {
		fmt.Fprintln(os.Stderr, "error: HOME is not set: agentbox uninstall does not know what to remove")
		return 1
	}
	ignoreInherited(os.Environ())
	home := sources.Home()
	p := uninstall.Paths{Root: root, Home: home, CacheHome: cacheHome()}
	p.ConfigFile, p.ConfigOld = configFiles(home, os.Getenv("AB_CONFIG"))
	e := release.NewEnv(root, os.Stdin, os.Stdout, os.Stderr)
	return uninstall.New(p, e, os.Stdout, os.Stderr).Run(args)
}

// cacheHome gives ${XDG_CACHE_HOME:-$HOME/.cache}.
func cacheHome() string {
	if cache := os.Getenv("XDG_CACHE_HOME"); cache != "" {
		return cache
	}
	return os.Getenv("HOME") + "/.cache"
}
