package manifest

import (
	"context"
	"slices"
	"strings"
	"testing"
	"testing/fstest"
)

const inventoryManifest = `format = 1
own_secrets = ["db"]
[settings.TRACKER_TEAMS]
list = true
check = "name"
lowercase = true
[settings.TRACKER_PORT]
check = "port"
[secrets.tok]
[secrets."team_{item}"]
for_each = "TRACKER_TEAMS"
[images]
app = "docker.io/x/tracker:1"
[[servers]]
name = "tracker"
url = "http://ab-mcp-tracker:8080/mcp"
caller = true
`

// The Inventory has each name that the Module can make, also when the
// Settings are not valid. It never gives a guess: a for_each that it
// cannot expand is a pattern, with the problem that tells why.
func TestInventory(t *testing.T) {
	e := New(Deps{Host: OSHost{}})
	fixed := []string{"tracker_db", "tracker_mcp_caller", "tracker_tok"}
	cases := []struct {
		name, manifest string
		settings       map[string]string
		forEach        []string
		patterns       []string
		problem        string // a part of the text of the one problem
	}{
		{name: "valid", settings: map[string]string{"TRACKER_TEAMS": "A b"},
			forEach: []string{"tracker_team_a", "tracker_team_b"}},
		{name: "no value"},
		{name: "another Setting is not valid", settings: map[string]string{"TRACKER_TEAMS": "a", "TRACKER_PORT": "x"},
			forEach: []string{"tracker_team_a"}},
		{name: "the list Setting is not valid", settings: map[string]string{"TRACKER_TEAMS": "a b_/"},
			patterns: []string{"tracker_team_{item}"}, problem: "TRACKER_TEAMS"},
		{name: "an item gives no name of a Secret", manifest: strings.Replace(inventoryManifest, `[secrets."team_{item}"]`, `[secrets."t{item}"]`, 1),
			settings: map[string]string{"TRACKER_TEAMS": "x ok"}, forEach: []string{"tracker_tx"},
			patterns: []string{"tracker_t{item}"}, problem: "is not a secret name"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if c.manifest == "" {
				c.manifest = inventoryManifest
			}
			m := load(t, fstest.MapFS{"module.toml": file(c.manifest)}, Local)
			if ps := m.Problems(); len(ps) > 0 {
				t.Fatal(ps)
			}
			s := Settings{}
			for k, v := range c.settings {
				s[k] = Value{Text: v, Place: "config.toml:1"}
			}
			inv := e.Inventory(context.Background(), m, s, Where{ConfigFile: "config.toml"})
			slices.Sort(inv.Secrets)
			if !slices.Equal(inv.Secrets, fixed) {
				t.Errorf("Secrets %q, want %q", inv.Secrets, fixed)
			}
			if want := []string{"docker.io/x/tracker:1"}; !slices.Equal(inv.Images, want) {
				t.Errorf("Images %q, want %q", inv.Images, want)
			}
			if !slices.Equal(inv.ForEachSecrets, c.forEach) {
				t.Errorf("ForEachSecrets %q, want %q", inv.ForEachSecrets, c.forEach)
			}
			if !slices.Equal(inv.Patterns, c.patterns) {
				t.Errorf("Patterns %q, want %q", inv.Patterns, c.patterns)
			}
			if c.problem == "" && len(inv.Problems) > 0 ||
				c.problem != "" && (len(inv.Problems) != 1 || !strings.Contains(inv.Problems[0].Text, c.problem)) {
				t.Errorf("Problems %+v, want %q", inv.Problems, c.problem)
			}
		})
	}
}

// A broken Module gives its problems and no name.
func TestInventoryOfABrokenModule(t *testing.T) {
	m := load(t, fstest.MapFS{"module.toml": file(inventoryManifest + "[[\n")}, Local)
	inv := New(Deps{Host: OSHost{}}).Inventory(context.Background(), m, Settings{}, Where{})
	if len(inv.Problems) == 0 {
		t.Error("no problem")
	}
	if len(inv.Images)+len(inv.Secrets)+len(inv.ForEachSecrets)+len(inv.Patterns) > 0 {
		t.Errorf("names of a broken Module: %+v", inv)
	}
}
