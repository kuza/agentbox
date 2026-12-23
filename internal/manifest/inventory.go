package manifest

import (
	"context"
	"slices"
	"strings"
)

// Inventory has the names of all that a Module can make, for an uninstall.
type Inventory struct {
	// Images are the references of the images of the Manifest and of the
	// images that agentbox builds.
	Images []string
	// Pins are the references that only an image pin gives. The user names
	// such an image, and can use it for other work.
	Pins []string
	// Secrets are the Podman names of the Secrets with no for_each, of the
	// own Secrets and of the Caller token.
	Secrets []string
	// ForEachSecrets are the Podman names of the Secrets with for_each that
	// the Settings give.
	ForEachSecrets []string
	// Patterns are the Podman names, as templates ("jira_team_{item}"), of
	// the Secrets with for_each that the Settings do not give. The caller
	// must never delete by a pattern.
	Patterns []string
	// Problems tell why there are Patterns. When Load found a problem, they
	// are its problems, and the Inventory has no name: the caller uses
	// module.index.
	Problems []Problem
}

// Inventory gives the names of all that the Module can make. It works also
// when the Settings are not valid: a problem of a Setting that no Secret
// uses changes nothing. A for_each that it cannot expand gives a pattern.
// It never runs code of the Module.
func (e *Engine) Inventory(ctx context.Context, m *Module, s Settings, w Where) Inventory {
	if len(m.problems) > 0 {
		return Inventory{Problems: m.Problems()}
	}
	var inv Inventory
	for _, img := range m.images {
		inv.Images = append(inv.Images, img.Ref)
	}
	inv.Secrets = append(slices.Clone(m.secrets), m.ownSecrets...)
	if m.callerSecret != "" {
		inv.Secrets = append(inv.Secrets, m.callerSecret)
	}
	v := e.View(ctx, m, s, w)
	inv.ForEachSecrets = v.ForEachSecrets
	for _, img := range v.Images {
		if !slices.Contains(inv.Images, img.Ref) {
			inv.Pins = append(inv.Pins, img.Ref)
		}
	}
	if m.f2 != nil {
		for _, b := range m.f2.builds {
			inv.Images = append(inv.Images, b.Image)
		}
	}
	for _, p := range v.Problems {
		// The step of the Secrets stops at a Broken problem. Thus some
		// names can be missing.
		if p.Kind == Broken && strings.HasPrefix(p.Key, "secrets.") {
			inv.Patterns = m.SecretPatterns()
			inv.Problems = append(inv.Problems, p)
			return inv
		}
	}
	for _, k := range words(m.v["secrets"]) {
		fe, ok := m.v["secrets."+k+".for_each"]
		if !ok {
			continue
		}
		for _, p := range v.Problems {
			if p.Kind == Setting && p.Key == m.full[fe] {
				inv.Patterns = append(inv.Patterns, m.spre+k)
				inv.Problems = append(inv.Problems, p)
				break
			}
		}
	}
	return inv
}

// SecretPatterns gives the Podman names, as templates, of the Secrets with
// for_each.
func (m *Module) SecretPatterns() []string {
	var out []string
	for _, k := range words(m.v["secrets"]) {
		if m.has("secrets." + k + ".for_each") {
			out = append(out, m.spre+k)
		}
	}
	return out
}
