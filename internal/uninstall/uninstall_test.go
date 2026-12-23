package uninstall

import (
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"testing"
)

// agentbox uninstall runs in tests/run.sh (test_uninstall_*). This test
// compares the names that the bash scripts have too.
func TestCoreImagesAreThoseOfConfigSh(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "lib", "config.sh"))
	if err != nil {
		t.Fatal(err)
	}
	for i, name := range []string{"IMAGE", "IMG_SQUID", "IMG_NGINX"} {
		m := regexp.MustCompile(`(?m)^` + name + `="([^"]*)"$`).FindSubmatch(data)
		if m == nil || string(m[1]) != coreImages[i] {
			t.Errorf("%s of lib/config.sh is %q, want %q", name, m, coreImages[i])
		}
	}
}

// Each volume ab-* that the scripts mount is in coreVolumes: another one
// would stay after an uninstall.
func TestCoreVolumesHaveTheVolumesOfTheScripts(t *testing.T) {
	var files []string
	for _, p := range []string{"run.sh", "lib/*.sh", "mcp/*/mcp.sh"} {
		found, _ := filepath.Glob(filepath.Join("..", "..", p))
		files = append(files, found...)
	}
	known := map[string]bool{}
	for _, v := range coreVolumes {
		known[v] = true
	}
	mount := regexp.MustCompile(`(?:-v |volume rm |volume create )"?(ab-[a-z0-9-]*[a-z0-9])\b`)
	found := 0
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		for _, m := range mount.FindAllSubmatch(data, -1) {
			found++
			if !known[string(m[1])] {
				t.Errorf("%s uses the volume %s, which is not in coreVolumes", f, m[1])
			}
		}
	}
	if found == 0 {
		t.Error("the test finds no volume in the scripts")
	}
}

// Each network ab-* that the scripts create by its name is in coreNetworks,
// and each one there is in the scripts. lib/forward.sh has the name in the
// variable net. Uninstall finds a network with a variable name
// (ab-fwd-<key>) through its sidecars.
func TestCoreNetworksAreThoseOfTheScripts(t *testing.T) {
	create := regexp.MustCompile(`(?:podman network create (?:--[a-z-]+ )*"?|\bnet=)(ab-[a-z0-9-]*[a-z0-9])\b`)
	var got []string
	for _, p := range []string{"run.sh", "lib/*.sh", "mcp/*/mcp.sh"} {
		files, _ := filepath.Glob(filepath.Join("..", "..", p))
		for _, f := range files {
			data, err := os.ReadFile(f)
			if err != nil {
				t.Fatal(err)
			}
			for _, m := range create.FindAllSubmatch(data, -1) {
				got = append(got, string(m[1]))
			}
		}
	}
	slices.Sort(got)
	if want := slices.Sorted(slices.Values(coreNetworks)); !slices.Equal(slices.Compact(got), want) {
		t.Errorf("the scripts create %q, coreNetworks has %q", got, want)
	}
}
