package main

import (
	"fmt"
	"io"
	"os"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/egress"
	"github.com/kuza/agentbox/internal/piext"
	"github.com/kuza/agentbox/internal/records"
	"github.com/kuza/agentbox/internal/release"
	"github.com/kuza/agentbox/internal/skills"
	"github.com/kuza/agentbox/internal/sources"
)

// runSync runs "agentbox sync-skills" and "agentbox sync-pi-extension",
// and gives the exit status. The old scripts sync-skills.sh and
// sync-pi-extension.sh run these commands.
func runSync(args []string) int {
	if _, root, err := paths(); err == nil {
		// As each command of an installed version (runRelease).
		release.NewEnv(root, os.Stdin, os.Stdout, os.Stderr).SyncAtStart()
	}
	ignoreInherited(os.Environ())
	kids := children.New()
	stop := kids.OnSignal()
	defer stop()
	if args[0] == "sync-skills" {
		return syncSkills(kids, args[1:], os.Stdout, os.Stderr)
	}
	return syncPiExtension(kids, args[1:], os.Stdout, os.Stderr)
}

// syncSkills runs "agentbox sync-skills [--remove] <git-url> [ref]". The
// environment variables are the ones of sync-skills.sh: SKILLS_ONLY,
// SKILLS_SUBDIR, SKILLS_PREFIX, AB_SKILLS_DIR, SKILLS_SOURCE and
// SKILLS_PIN.
func syncSkills(kids *children.Children, args []string, stdout, stderr io.Writer) int {
	remove := len(args) > 0 && args[0] == "--remove"
	if remove {
		args = args[1:]
	}
	o := skills.Options{
		Dir:    os.Getenv("AB_SKILLS_DIR"),
		Only:   os.Getenv("SKILLS_ONLY"),
		Subdir: os.Getenv("SKILLS_SUBDIR"),
		Source: os.Getenv("SKILLS_SOURCE"),
		Pin:    os.Getenv("SKILLS_PIN"),
	}
	if len(args) > 0 {
		o.URL = args[0]
	}
	if len(args) > 1 {
		o.Ref = args[1]
	}
	o.Prefix, o.PrefixSet = os.LookupEnv("SKILLS_PREFIX")
	if o.Dir == "" {
		o.Dir = sources.Home() + "/skills"
	}
	if remove {
		return skills.Remove(o, stdout, stderr)
	}
	return skills.Sync(kids, o, stdout, stderr)
}

// syncPiExtension runs "agentbox sync-pi-extension <name> <git-url> [ref]"
// and "agentbox sync-pi-extension --remove <name>". The environment
// variables are the ones of sync-pi-extension.sh: AB_PI_EXTENSIONS_PIN and
// AB_PI_EXTENSIONS_SOURCE.
func syncPiExtension(kids *children.Children, args []string, stdout, stderr io.Writer) int {
	home := sources.Home()
	if len(args) > 0 && args[0] == "--remove" {
		if len(args) < 2 || args[1] == "" {
			fmt.Fprintln(stderr, "usage: agentbox sync-pi-extension --remove <name>")
			return 1
		}
		return piext.Remove(home, args[1], stdout, stderr)
	}
	if len(args) < 2 || args[0] == "" || args[1] == "" {
		fmt.Fprintln(stderr, "usage: agentbox sync-pi-extension <name> <git-url> [ref]")
		return 1
	}
	o := piext.Options{
		Name:   args[0],
		URL:    args[1],
		Home:   home,
		Pin:    os.Getenv("AB_PI_EXTENSIONS_PIN"),
		Source: os.Getenv("AB_PI_EXTENSIONS_SOURCE"),
	}
	if len(args) > 2 {
		o.Ref = args[2]
	}
	return piext.Sync(kids, o, stdout, stderr)
}

// internalEgressHosts computes the hosts of the Egress groups and of the
// Modules, for egress_init (lib/egress.sh):
//
//	agentbox internal egress-hosts <schema dir> <home dir> <your groups dir> <shared groups dir>
//	    <AB_EGRESS> <agent> <groups of the agent> [<host> <module>]...
//
// The groups of the agent are separated by spaces. Each argument after
// them is one "<host> <module>" item, with one space. Each record is one
// host, in lower case. Exit 2: an error stops the start, with the reason
// on stderr, and no record.
func internalEgressHosts(args []string, stdout, stderr io.Writer) int {
	if len(args) < 7 {
		fmt.Fprintln(stderr, "agentbox internal egress-hosts: usage: egress-hosts <schema dir> <home dir> <your groups dir>"+
			" <shared groups dir> <AB_EGRESS> <agent> <groups of the agent> [<host> <module>]...")
		return 2
	}
	r := egress.Request{
		SchemaDir: args[0], Home: args[1], UserDir: args[2], SharedDir: args[3],
		List: args[4], Agent: args[5], AgentGroups: sources.SplitList(args[6]), Modules: args[7:],
	}
	hosts, ok := egress.Hosts(r, stderr)
	if !ok {
		return 2
	}
	w := records.NewWriter(stdout)
	for _, h := range hosts {
		if err := w.Record(h); err != nil {
			fmt.Fprintf(stderr, "agentbox internal egress-hosts: %v\n", err)
			return 1
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintf(stderr, "agentbox internal egress-hosts: %v\n", err)
		return 1
	}
	return 0
}

// internalEgressConf writes the squid include for the hosts, for
// egress_write_conf (lib/egress.sh):
//
//	agentbox internal egress-conf <file> [<host>]...
func internalEgressConf(args []string, stdout, stderr io.Writer) int {
	if len(args) < 1 || args[0] == "" {
		fmt.Fprintln(stderr, "agentbox internal egress-conf: usage: egress-conf <file> [<host>]...")
		return 2
	}
	if err := egress.WriteConf(args[0], args[1:]); err != nil {
		fmt.Fprintf(stderr, "agentbox internal egress-conf: %v\n", err)
		return 1
	}
	return 0
}

// internalSkillsSources installs and removes the skills of the skill
// Sources, for skills_sources (lib/skills.sh):
//
//	agentbox internal skills-sources <schema dir> <home dir> <your sources dir> <shared sources dir>
//	    <skills dir> <warnings file> <AB_SKILLS>
//
// The messages and the output of each sync go to stderr. An empty
// warnings file is no file. Exit 2: a bad Source stops the start.
func internalSkillsSources(args []string, stdout, stderr io.Writer) int {
	if len(args) != 7 {
		fmt.Fprintln(stderr, "agentbox internal skills-sources: usage: skills-sources <schema dir> <home dir>"+
			" <your sources dir> <shared sources dir> <skills dir> <warnings file> <AB_SKILLS>")
		return 2
	}
	kids := children.New()
	stop := kids.OnSignal()
	defer stop()
	st := skills.Start{
		SchemaDir: args[0], Home: args[1], UserDir: args[2], SharedDir: args[3], SkillsDir: args[4],
		Warn: sources.Warner{Stderr: stderr, File: args[5]}, List: args[6], Stderr: stderr,
	}
	if !skills.Sources(kids, st) {
		return 2
	}
	return 0
}

// internalPiExtensionsSources installs and removes the pi extensions of
// the pi extension Sources, for pi_extensions_sources
// (lib/pi-extensions.sh):
//
//	agentbox internal pi-extensions-sources <schema dir> <home dir> <your sources dir> <shared sources dir>
//	    <your skill sources dir> <shared skill sources dir> <warnings file> <AB_PI_EXTENSIONS> <AB_SKILLS>
//
// The messages and the output of each sync go to stderr. An empty
// warnings file is no file. Exit 2: a bad Source stops the start.
func internalPiExtensionsSources(args []string, stdout, stderr io.Writer) int {
	if len(args) != 9 {
		fmt.Fprintln(stderr, "agentbox internal pi-extensions-sources: usage: pi-extensions-sources <schema dir> <home dir>"+
			" <your sources dir> <shared sources dir> <your skill sources dir> <shared skill sources dir>"+
			" <warnings file> <AB_PI_EXTENSIONS> <AB_SKILLS>")
		return 2
	}
	kids := children.New()
	stop := kids.OnSignal()
	defer stop()
	st := piext.Start{
		SchemaDir: args[0], Home: args[1], UserDir: args[2], SharedDir: args[3],
		SkillsUserDir: args[4], SkillsSharedDir: args[5],
		Warn: sources.Warner{Stderr: stderr, File: args[6]}, List: args[7], Skills: args[8], Stderr: stderr,
	}
	if !piext.Sources(kids, st) {
		return 2
	}
	return 0
}
