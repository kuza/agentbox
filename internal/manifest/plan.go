package manifest

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"slices"

	"github.com/kuza/agentbox/internal/consent"
)

// Plan is what runtime makes for a Module. It holds no value of a Secret:
// a Secret is its Podman name, and a slot with secret = true is a reference
// to the file of the Hook cache. The lists have the order of the Manifest.
type Plan struct {
	Module string `json:"module"`
	Owner  string `json:"owner"` // the owner key
	// Builds are the images that runtime builds before the Sidecars.
	Builds []Build `json:"builds,omitempty"`
	// Networks are the own networks of the Module.
	Networks []Network `json:"networks,omitempty"`
	// Generate are the Podman names of the Secrets with a random value that
	// runtime makes one time.
	Generate []string `json:"generate,omitempty"`
	// CallerSecret is the Podman name of the Caller token, or "".
	CallerSecret string `json:"caller_secret,omitempty"`
	// HostAccess are the items that the Module gets, with their values.
	HostAccess []HostAccess `json:"host_access,omitempty"`
	// Slots are the answers of the start Hook.
	Slots []Slot `json:"slots,omitempty"`
	// Sidecars are in the order of their start: an upstream comes first.
	Sidecars []Sidecar `json:"sidecars,omitempty"`
	Warnings []string  `json:"warnings,omitempty"`
}

// Build is an image that agentbox builds on this host.
type Build struct {
	Name          string `json:"name"`          // the name in the Manifest
	Image         string `json:"image"`         // localhost/agentbox-<module>...
	Containerfile string `json:"containerfile"` // an absolute path
	Context       string `json:"context"`       // an absolute path
	// Fingerprint is the value of the label agentbox.build. It covers the
	// Containerfile and the inputs of the Manifest.
	Fingerprint string `json:"fingerprint"`
}

// Network is an own network. Internal is always true: runtime makes it
// with --internal, and takes the Module away when a network with this name
// is not --internal.
type Network struct {
	Name     string `json:"name"`
	Internal bool   `json:"internal"`
}

// ImageKind tells where the image of a Sidecar comes from.
type ImageKind string

const (
	ImageRegistry ImageKind = "registry" // Ref is the reference to pull
	ImageCore     ImageKind = "core"     // Name is the symbolic name; the core pins it
	ImageBuild    ImageKind = "build"    // Ref is the image of a Build
)

// SidecarImage is the image of a Sidecar.
type SidecarImage struct {
	Kind ImageKind `json:"kind"`
	Name string    `json:"name"`
	Ref  string    `json:"ref,omitempty"`
}

// Sidecar is one container.
type Sidecar struct {
	Name     string       `json:"name"`
	Image    SidecarImage `json:"image"`
	Networks []string     `json:"networks"`
	DNS      []string     `json:"dns,omitempty"`
	// Upstream is the Sidecar that this one sends its requests to. runtime
	// makes this one again when the container of Upstream is a new one (the
	// label agentbox.upstream).
	Upstream string `json:"upstream,omitempty"`
	// Parts is the order of env, secret_env, secret_files and files in the
	// Manifest. runtime gives the Podman arguments in this order. Thus a
	// Manifest can keep the arguments, and the config hash, of an mcp.sh.
	Parts       []string     `json:"parts,omitempty"`
	Env         []EnvVar     `json:"env,omitempty"`
	SecretEnv   []SecretEnv  `json:"secret_env,omitempty"`
	SecretFiles []SecretFile `json:"secret_files,omitempty"`
	Mounts      []Mount      `json:"files,omitempty"`
	Args        []string     `json:"args,omitempty"`
}

// EnvVar is a variable of the environment.
type EnvVar struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// SecretEnv is a variable with the value of a Secret (a Podman name).
type SecretEnv struct {
	Name   string `json:"name"`
	Secret string `json:"secret"`
}

// SecretFile is a file in the Sidecar with the value of a Secret. The
// default place of Podman is /run/secrets/<Podman name>.
type SecretFile struct {
	Secret string `json:"secret"`
	Path   string `json:"path"`
}

// MountKind tells where the content of a mounted file comes from.
type MountKind string

const (
	MountFile     MountKind = "file"      // Content
	MountHostFile MountKind = "host_file" // the HostAccess item From
	MountSlot     MountKind = "slot"      // the Slot From
)

// Mount is a file that runtime writes as a copy and mounts read-only.
type Mount struct {
	Kind MountKind `json:"kind"`
	Path string    `json:"path"` // the path in the Sidecar
	// Copy is the name of the copy in the directory of the Sidecar in the
	// cache.
	Copy    string `json:"copy"`
	From    string `json:"from,omitempty"`
	Content string `json:"content,omitempty"`
}

// AccessKind is a kind of Host access. The set is closed: the relay comes
// with a later step.
type AccessKind string

const (
	AccessFile    AccessKind = "file"
	AccessProgram AccessKind = "program"
)

// HostAccess is one item of Host access with its resolved values.
type HostAccess struct {
	Kind AccessKind `json:"kind"`
	Name string     `json:"name"`
	// Setting is the full name of the Setting with the path or the command,
	// or "" for a path of the Manifest.
	Setting string `json:"setting,omitempty"`
	// Path is the absolute path of the file or the program, as the user or
	// PATH names it. A message shows it.
	Path string `json:"path"`
	// Target is Path with no links. The rules apply to it, and runtime
	// reads this path.
	Target string `json:"target"`
	// Args are the arguments of the program: the other words of the Setting,
	// then the words of the Manifest.
	Args []string `json:"args,omitempty"`
	Port int      `json:"port,omitempty"`
	// Secret is the Podman name of the bridge key of a host program.
	Secret string `json:"secret,omitempty"`
	// Confirm has the values that are not from the Manifest. Each one needs
	// a confirmation.
	Confirm []ConfirmKey `json:"confirm,omitempty"`
}

// ConfirmKey names one value that the user must confirm. The content of a
// host file is not a part of it.
type ConfirmKey struct {
	Owner   string `json:"owner"`
	Setting string `json:"setting"`
	Value   string `json:"value"`
}

// AccessRules is the port to the rules of Host access: the places that an
// agent can write, the owner and mode rule, and the confirmations.
type AccessRules interface {
	// Check gives the reason why the Module cannot have the item, or "".
	Check(ctx context.Context, m *Module, w Where, a HostAccess) (reason string, err error)
}

// HookStep is a step of a Hook.
type HookStep string

const (
	StepCheck       HookStep = "check"
	StepStart       HookStep = "start"
	StepSecretValue HookStep = "secret_value"
)

// HookRunner is the port to the Hooks.
type HookRunner interface {
	// Run runs one step of a Hook. An error is a failure of the Hook: no
	// image, a limit, a bad answer. The runner checks the Consent record
	// again for a Module from git.
	Run(ctx context.Context, req HookRequest) (HookAnswer, error)
}

// HookRequest is one step of a Hook.
type HookRequest struct {
	Owner string // the owner key
	Tree  string // the git tree id of the Module
	Step  HookStep
	// Image is the image of the Manifest. An image pin does not apply. A
	// zero Image is the agentbox image.
	Image   Image
	Program string // the path of the program in the Module
	Code    []byte // the bytes of the program that Load read
	Input   []byte // the JSON input: the exact bytes that a cache hashes
	// Files are the host files of the Hook. The runner gives it a copy of
	// each one.
	Files []HostAccess
	Slots []Slot // the declared slots, with no content
}

// HookAnswer is the answer of a Hook.
type HookAnswer struct {
	// Problems are the reasons of the step check. Empty: the values are good.
	Problems []string
	// TakeAway is the reason of the step start to take the Module away, or
	// "".
	TakeAway string
	Slots    []Slot
}

// Slot is an answer slot of a Hook. The answer of a slot with secret = true
// has only File: the path of the protected file. Another slot has only
// Content.
type Slot struct {
	Name    string `json:"name"`
	Secret  bool   `json:"secret,omitempty"`
	Content string `json:"content,omitempty"`
	File    string `json:"file,omitempty"`
}

// Result is the result of Engine.Plan: a Plan or a Refusal.
type Result struct {
	View    View
	Plan    *Plan    // nil when there is a Refusal
	Refusal *Refusal // nil when there is a Plan
}

// Refusal tells why a Module has no Plan. For Keep, Problems has one item.
type Refusal struct {
	Problems []Problem
	Effect   Effect
}

func isNotExist(err error) bool { return errors.Is(err, fs.ErrNotExist) }

// refusal gives the Refusal of ps, which has one item or more. A problem
// with the effect Keep wins, and then only it shows, as in mcp_load.
func refusal(ps []Problem) *Refusal {
	for _, p := range ps {
		if p.Effect == Keep {
			return &Refusal{Problems: []Problem{p}, Effect: Keep}
		}
	}
	return &Refusal{Problems: ps, Effect: TakeAway}
}

// Plan makes the Plan of the Module m, or a Refusal. It does these steps,
// and stops at the first one with a problem:
//
//  1. Allowed: a Module from git needs the Consent proof p.
//  2. The problems of the View.
//  3. The rules of Host access, for each item (AccessRules).
//  4. The step check of the Hook, then its step start. The answer fills
//     only the declared slots.
//
// Before step 1, Plan computes the View. Thus the Result has a View also when
// Allowed refuses. View runs no code of the Module, but it looks at the host
// files that the Manifest names. The View of the Result is always the result
// of Engine.View. The error is
// ErrScript for a Module with an mcp.sh, an error of ctx, or a fault of a
// port.
func (e *Engine) Plan(ctx context.Context, m *Module, s Settings, w Where, p consent.Proof) (Result, error) {
	if m.IsScript() {
		return Result{}, ErrScript
	}
	res := Result{View: e.View(ctx, m, s, w)}
	if err := ctx.Err(); err != nil {
		return Result{}, err
	}
	refuse := func(ps ...Problem) (Result, error) {
		res.Refusal = refusal(ps)
		return res, nil
	}
	if problem := m.Allowed(p); problem != nil {
		return refuse(*problem)
	}
	if len(res.View.Problems) > 0 {
		return refuse(res.View.Problems...)
	}
	plan := *res.View.plan
	var refused []Problem
	for _, a := range plan.HostAccess {
		reason := "this agentbox cannot check the host access of a module yet"
		if e.access != nil {
			var err error
			if reason, err = e.access.Check(ctx, m, w, a); err != nil {
				return Result{}, err
			}
		}
		if reason != "" {
			refused = append(refused, Problem{Code: "host-access", Key: a.Name, Kind: Access, Effect: TakeAway, Text: messageText(reason) + " (host-access)"})
		}
	}
	if len(refused) > 0 {
		return refuse(refused...)
	}
	if m.f2 != nil && m.f2.hook != nil {
		ps, err := e.runHook(ctx, m, res.View, &plan)
		if err != nil {
			return Result{}, err
		}
		if len(ps) > 0 {
			return refuse(ps...)
		}
	}
	res.Plan = &plan
	return res, nil
}

// runHook runs the steps check and start, and fills the slots of plan.
func (e *Engine) runHook(ctx context.Context, m *Module, v View, plan *Plan) ([]Problem, error) {
	h := m.f2.hook
	req := HookRequest{Owner: m.OwnerKey(), Tree: m.Tree(), Image: h.image, Program: h.program, Code: h.code, Slots: h.slots}
	for _, a := range plan.HostAccess {
		if slices.Contains(h.files, a.Name) {
			req.Files = append(req.Files, a)
		}
	}
	for _, step := range []HookStep{StepCheck, StepStart} {
		if !slices.Contains(h.steps, step) {
			continue
		}
		req.Step = step
		// Each call gets its own bytes: the runner cannot change the Module.
		req.Code, req.Slots, req.Input = slices.Clone(h.code), slices.Clone(h.slots), hookInput(step, m, v, req.Files)
		effect := Keep
		if step == StepStart && h.takeAway {
			effect = TakeAway
		}
		failure := func(text string) []Problem {
			return []Problem{{Code: "hook-failure", Key: string(step), Kind: HookFailure, Effect: effect,
				Text: fmt.Sprintf("the hook failed at the step %s: %s (hook-failure)", step, messageText(text))}}
		}
		if e.hooks == nil {
			return failure("this agentbox cannot run a hook yet"), nil
		}
		ans, err := e.hooks.Run(ctx, req)
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if err != nil {
			return failure(err.Error()), nil
		}
		reasons := ans.Problems
		if step == StepStart && ans.TakeAway != "" {
			reasons = []string{ans.TakeAway}
		} else if step == StepStart && len(ans.Problems) > 0 || step == StepCheck && (ans.TakeAway != "" || len(ans.Slots) > 0) {
			return failure("the answer has the form of another step"), nil
		}
		if len(reasons) > 0 {
			var ps []Problem
			for _, text := range reasons {
				ps = append(ps, Problem{Code: "hook", Key: string(step), Kind: Hook, Effect: TakeAway, Text: messageText(text) + " (hook)"})
			}
			return ps, nil
		}
		if step == StepCheck {
			continue
		}
		var why string
		if plan.Slots, why = fillSlots(h.slots, ans.Slots); why != "" {
			return failure(why), nil
		}
	}
	return nil, nil
}

// fillSlots puts the answer into the declared slots. Each declared slot
// needs one answer, and no other slot can have one.
func fillSlots(declared, answer []Slot) (slots []Slot, why string) {
	for _, a := range answer {
		if !slices.ContainsFunc(declared, func(d Slot) bool { return d.Name == a.Name }) {
			return nil, "the manifest has no slot '" + shownText(a.Name) + "'"
		}
	}
	for _, d := range declared {
		n := 0
		for _, a := range answer {
			if a.Name != d.Name {
				continue
			}
			n++
			d.Content, d.File = a.Content, a.File
		}
		switch {
		case n != 1:
			return nil, fmt.Sprintf("the answer has the slot '%s' %d times", d.Name, n)
		case d.Secret && (d.Content != "" || d.File == ""), !d.Secret && d.File != "":
			// A Plan holds no secret value.
			return nil, "the answer has the slot '" + d.Name + "' in the wrong form"
		}
		slots = append(slots, d)
	}
	return slots, ""
}

// hookInput gives the JSON input of a step: the step, the name of the
// Module, the Settings by the names of the Manifest (a list Setting is a
// list), and the path of each host file for the messages. It has no
// Secret.
func hookInput(step HookStep, m *Module, v View, files []HostAccess) []byte {
	in := struct {
		Step     HookStep          `json:"step"`
		Module   string            `json:"module"`
		Settings map[string]any    `json:"settings"`
		Files    map[string]string `json:"files"`
	}{step, m.name, map[string]any{}, map[string]string{}}
	for _, s := range v.Settings {
		name := s.Key
		if s.Short != "" {
			name = s.Short
		}
		if s.List {
			in.Settings[name] = append([]string{}, s.Items...)
		} else {
			in.Settings[name] = s.Value
		}
	}
	for _, f := range files {
		in.Files[f.Name] = f.Path
	}
	// The keys of a map are sorted: the same values give the same bytes.
	b, err := json.Marshal(in)
	if err != nil {
		panic(err) // strings and lists of strings: this does not occur
	}
	return b
}
