package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/kuza/agentbox/internal/children"
	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/records"
	"github.com/kuza/agentbox/internal/runtime"
)

// internalModuleApply starts a Module of format 2, for mcp_start_all
// (lib/mcp.sh): it makes the Plan, and runtime.Apply makes Podman match it.
//
//	agentbox internal module-apply <config file> <nginx image> <0|1> <schema dir> <name> <shared|local|git> <dir> [<owner key>...]
//
// With 1, each Sidecar is made again (AB_RESTART). The owner keys are those
// of the Modules in AB_MCP. The standard input has the values of the
// Settings, as for manifest-load. The records have three fields:
//
//	warning  <text>
//	sidecar  <container>: a Sidecar of the Module
//	left-out <keep|take-away> <reason>
//
// With left-out, the start leaves the Module out: with take-away, what it
// runs must go too. Any exit status that is not 0 is a failure of the
// command, with the reason on stderr.
func internalModuleApply(args []string, stdout, stderr io.Writer) int {
	if len(args) < 7 || (args[2] != "0" && args[2] != "1") {
		fmt.Fprintf(stderr, "agentbox internal module-apply: usage: module-apply <config file> <nginx image> <0|1> <schema dir> <name> <shared|local|git> <dir> [<owner key>...]\n")
		return 2
	}
	recs, err := moduleApply(args, os.Stdin, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "agentbox internal module-apply: %v\n", err)
		return 1
	}
	w := records.NewWriter(stdout)
	for _, r := range recs {
		if err := w.Record(r[:]...); err != nil {
			fmt.Fprintf(stderr, "agentbox internal module-apply: %v\n", err)
			return 1
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintf(stderr, "agentbox internal module-apply: %v\n", err)
		return 1
	}
	return 0
}

func moduleApply(args []string, stdin io.Reader, stderr io.Writer) ([][3]string, error) {
	in, err := io.ReadAll(stdin)
	if err != nil {
		return nil, err
	}
	m, err := loadModule(args[3], args[4], args[5], args[6])
	if err != nil {
		return nil, err
	}
	s, err := settingValues(in, m)
	if err != nil {
		return nil, err
	}
	leftOut := func(e manifest.Effect, text string) [][3]string {
		effect := "keep"
		if e == manifest.TakeAway {
			effect = "take-away"
		}
		return [][3]string{{"left-out", effect, text}}
	}
	// A Module from git refuses the proof None: format 2 is not open there.
	e := manifest.New(manifest.Deps{Host: manifest.OSHost{}})
	res, err := e.Plan(context.Background(), m, s, hostPlaces(args[0]), consent.None())
	if err != nil {
		return nil, err
	}
	if res.Refusal != nil {
		// Three reasons at most, as in mcp_check_secrets.
		var why []string
		for _, p := range res.Refusal.Problems[:min(3, len(res.Refusal.Problems))] {
			why = append(why, p.Text)
		}
		return leftOut(res.Refusal.Effect, strings.Join(why, ";")), nil
	}
	kids := children.New()
	defer kids.OnSignal()()
	r := &runtime.Runtime{
		Kids: kids, Stderr: stderr, Cache: cacheHome() + "/agentbox",
		Nginx: args[1], Restart: args[2] == "1", Listed: args[7:],
	}
	var recs [][3]string
	for _, text := range res.Plan.Warnings {
		recs = append(recs, [3]string{"warning", text})
	}
	if fail := r.Apply(res.Plan); fail != nil {
		return append(recs, leftOut(fail.Effect, fail.Text)...), nil
	}
	for _, s := range res.Plan.Sidecars {
		recs = append(recs, [3]string{"sidecar", s.Name})
	}
	return recs, nil
}
