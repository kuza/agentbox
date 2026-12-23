package manifest

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	goflag "flag"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/settings"
)

// go test ./internal/manifest -run TestFormat2Golden -update writes the
// files expected and expected.err again. Read the diff.
var update = goflag.Bool("update", false, "write the golden files of tests/manifest-2 again")

const goldenDir = "../../tests/manifest-2"

// fakeHooks gives fixed answers from hook.json, and records the requests.
type fakeHooks struct {
	answers map[HookStep]struct {
		HookAnswer
		Error string
	}
	calls []HookRequest
}

func (f *fakeHooks) Run(_ context.Context, req HookRequest) (HookAnswer, error) {
	f.calls = append(f.calls, req)
	a, ok := f.answers[req.Step]
	if !ok {
		return HookAnswer{}, errors.New("no answer for the step " + string(req.Step))
	}
	if a.Error != "" {
		return HookAnswer{}, errors.New(a.Error)
	}
	return a.HookAnswer, nil
}

func unmarshalHooks(f *fakeHooks, text string) error {
	return json.Unmarshal([]byte(text), &f.answers)
}

// fakeAccess refuses each item with its reason, or accepts each one.
type fakeAccess string

func (f fakeAccess) Check(context.Context, *Module, Where, HostAccess) (string, error) {
	return string(f), nil
}

// golden is one case of tests/manifest-2, copied into a directory of its
// own: the modes of its files are then fixed.
type golden struct {
	dir   string
	m     *Module
	s     Settings
	where Where
	deps  Deps
	hooks *fakeHooks
}

func openGolden(t *testing.T, name string) golden {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	ctx := map[string]string{}
	data, err := os.ReadFile(filepath.Join(goldenDir, name, "context"))
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.Lines(string(data)) {
		k, v, _ := strings.Cut(strings.TrimSpace(line), "=")
		ctx[k] = v
	}
	copyTree(t, filepath.Join(goldenDir, name), dir)
	if ctx["module"] != "" {
		copyTree(t, filepath.Join(goldenDir, ctx["module"], "module"), filepath.Join(dir, "module"))
	}
	origin := map[string]Origin{"shared": Shared, "local": Local}[ctx["origin"]]
	mod := filepath.Join(dir, "module")
	m, err := loadSource(os.DirFS(mod), Source{Name: ctx["name"], Origin: origin, Dir: mod, SchemaDir: schemaDir}, true)
	if err != nil {
		t.Fatal(err)
	}
	g := golden{dir: dir, m: m, s: Settings{}, hooks: &fakeHooks{}}
	if file := filepath.Join(dir, "settings.toml"); exists(file) {
		res, err := settings.Load(settings.Request{Schema: filepath.Join(schemaDir, "config.toml"), File: file, Keys: m.SettingKeys()})
		if err != nil {
			t.Fatal(err)
		}
		for _, v := range res.Values {
			g.s[v.Key] = Value{Text: v.Value, Place: v.Place}
		}
	}
	if data, err := os.ReadFile(filepath.Join(dir, "hook.json")); err == nil {
		if err := unmarshalHooks(g.hooks, string(data)); err != nil {
			t.Fatalf("hook.json: %v", err)
		}
	}
	access := fakeAccess("")
	if ctx["access"] == "refuse" {
		access = "an agent can write this place"
	}
	g.where = Where{Base: dir, ConfigFile: "config.toml", Home: filepath.Join(dir, "home"), Path: []string{filepath.Join(dir, "bin")}}
	g.deps = Deps{Host: OSHost{}, Hooks: g.hooks, Access: access}
	return g
}

func exists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

// copyTree copies the files of src. A file has the mode 600, or 700 when
// its owner can run it.
func copyTree(t *testing.T, src, dst string) {
	t.Helper()
	err := filepath.WalkDir(src, func(p string, e fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, p)
		if e.IsDir() {
			return os.MkdirAll(filepath.Join(dst, rel), 0o700)
		}
		info, err := e.Info()
		if err != nil {
			return err
		}
		data, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		return os.WriteFile(filepath.Join(dst, rel), data, 0o600|info.Mode()&0o100)
	})
	if err != nil {
		t.Fatal(err)
	}
}

func (g golden) plan(t *testing.T) Result {
	t.Helper()
	res, err := New(g.deps).Plan(context.Background(), g.m, g.s, g.where, consent.None())
	if err != nil {
		t.Fatal(err)
	}
	if (res.Plan == nil) == (res.Refusal == nil) {
		t.Fatalf("a Plan and a Refusal, or none: %+v", res)
	}
	return res
}

// TestFormat2Golden runs each case of tests/manifest-2 through Plan. The
// README there describes the files.
func TestFormat2Golden(t *testing.T) {
	cases, err := filepath.Glob(filepath.Join(goldenDir, "*", "context"))
	if err != nil || len(cases) < 25 {
		t.Fatalf("%d cases, want 25 or more: %v", len(cases), err)
	}
	for _, c := range cases {
		name := filepath.Base(filepath.Dir(c))
		t.Run(name, func(t *testing.T) {
			g := openGolden(t, name)
			res := g.plan(t)
			// The View of Plan is the View of View.
			if v := New(g.deps).View(context.Background(), g.m, g.s, g.where); !reflect.DeepEqual(v, res.View) {
				t.Errorf("Plan has another View:\n%+v\n%+v", res.View, v)
			}
			file, got := "expected", ""
			if res.Plan != nil {
				var b bytes.Buffer
				enc := json.NewEncoder(&b)
				enc.SetEscapeHTML(false)
				enc.SetIndent("", "  ")
				if err := enc.Encode(res.Plan); err != nil {
					t.Fatal(err)
				}
				got = b.String()
			} else {
				file, got = "expected.err", "effect="+map[Effect]string{Keep: "keep", TakeAway: "take-away"}[res.Refusal.Effect]+"\n"
				for _, p := range res.Refusal.Problems {
					at := p.Key
					if p.Kind == Broken {
						at = fmt.Sprintf("%s:%d", p.File, p.Line)
					}
					got += at + ": " + p.Code + "\n  " + p.Text + "\n"
				}
			}
			got = strings.ReplaceAll(got, g.dir, "<case>")
			path := filepath.Join(goldenDir, name, file)
			if *update {
				if err := os.WriteFile(path, []byte(got), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			want, err := os.ReadFile(path)
			if err != nil {
				t.Fatalf("%v; got\n%s", err, got)
			}
			if got != string(want) {
				t.Errorf("got\n%s\nwant\n%s", got, want)
			}
		})
	}
}

// podmanRun gives the "podman run" line that today's start makes for the
// Sidecar s, in the form of tests/golden.
func podmanRun(p *Plan, s Sidecar) string {
	args := []string{"podman run -d --replace --name", s.Name, "--label agentbox.config=<hash> --label agentbox.module=" + p.Owner}
	add := func(a ...string) { args = append(args, a...) }
	for _, n := range s.Networks {
		add("--network", n)
	}
	for _, d := range s.DNS {
		add("--dns", d)
	}
	if s.Upstream != "" {
		add("--label", "agentbox.upstream="+s.Upstream+"-1")
	}
	for _, part := range s.Parts {
		switch part {
		case "env":
			for _, e := range s.Env {
				add("-e", e.Name+"="+e.Value)
			}
		case "secret_env":
			for _, e := range s.SecretEnv {
				add("--secret", e.Secret+",type=env,target="+e.Name)
			}
		case "secret_files":
			for _, f := range s.SecretFiles {
				opt := f.Secret
				if f.Path != "/run/secrets/"+f.Secret {
					opt += ",target=" + f.Path
				}
				add("--secret", opt)
			}
		case "files":
			for _, m := range s.Mounts {
				add("-v", "<T>/home/.cache/agentbox/sidecars/"+s.Name+"/"+m.Copy+":"+m.Path+":ro,Z")
			}
		}
	}
	image := s.Image.Ref
	if s.Image.Kind == ImageCore {
		image = "docker.io/library/nginx:alpine"
	}
	return strings.Join(append(append(args, image), s.Args...), " ")
}

// The Manifests of the cases with the name of a shared Module are drafts
// for the tickets that move the Module. Their Plan holds all that the start
// of today gives to Podman: tests/golden/<module> has the lines of the bash
// start with the same Settings.
func TestPlanHasTheSidecarsOfToday(t *testing.T) {
	for _, name := range []string{"grafana", "graylog", "github", "woodpecker", "bb4", "dbhub"} {
		data, err := os.ReadFile(filepath.Join("..", "..", "tests", "golden", name))
		if err != nil {
			t.Fatal(err)
		}
		var want, got []string
		for line := range strings.Lines(string(data)) {
			if strings.HasPrefix(line, "podman run -d --replace --name ab-mcp-") {
				want = append(want, strings.TrimSpace(line))
			}
		}
		res := openGolden(t, name).plan(t)
		if res.Plan == nil {
			t.Fatalf("%s: %+v", name, res.Refusal)
		}
		for _, s := range res.Plan.Sidecars {
			got = append(got, podmanRun(res.Plan, s))
		}
		slices.Sort(want)
		slices.Sort(got)
		if !slices.Equal(got, want) {
			t.Errorf("%s: got\n%s\nwant\n%s", name, strings.Join(got, "\n"), strings.Join(want, "\n"))
		}
	}
}

// A Plan holds no secret value, and a Hook gets none: the input has only
// the step, the Settings and the paths of the host files.
func TestHookRequest(t *testing.T) {
	g := openGolden(t, "dbhub")
	if res := g.plan(t); res.Plan == nil {
		t.Fatalf("%+v", res.Refusal)
	}
	if len(g.hooks.calls) != 1 {
		t.Fatalf("%d calls, want 1", len(g.hooks.calls))
	}
	req := g.hooks.calls[0]
	file := filepath.Join(g.dir, "home", "dbhub.toml")
	if want := `{"step":"start","module":"dbhub","settings":{},"files":{"sources":` + strconv.Quote(file) + `}}`; string(req.Input) != want {
		t.Errorf("input %s, want %s", req.Input, want)
	}
	if req.Image != (Image{}) || req.Program != "config.py" || string(req.Code) != "print(\"{}\")\n" || req.Owner != "dbhub" ||
		req.Tree != g.m.Tree() || len(req.Files) != 1 || req.Files[0].Target != file || !slices.Equal(req.Slots, []Slot{{Name: "config", Secret: true}}) {
		t.Errorf("request %+v", req)
	}

	// The pin of the image applies to the Sidecar, never to the Hook. A
	// list Setting is a list, and the names are those of the Manifest.
	g = openGolden(t, "rules-git")
	res := g.plan(t)
	if res.Plan == nil {
		t.Fatalf("%+v", res.Refusal)
	}
	req = g.hooks.calls[0]
	pin := g.s["GITMOD_JIRA_CLOUD__SERVER_IMAGE"].Text
	if res.Plan.Sidecars[0].Image.Ref != pin || req.Image.Name != "server" || req.Image.Ref == pin || !regexp.MustCompile(`@sha256:0123456789`).MatchString(req.Image.Ref) {
		t.Errorf("pin %s: the sidecar has %s, the hook has %s", pin, res.Plan.Sidecars[0].Image.Ref, req.Image.Ref)
	}
	if !strings.Contains(string(req.Input), `"TEAMS":["red","blue"]`) || strings.Contains(string(req.Input), "GITMOD_") {
		t.Errorf("input %s", req.Input)
	}
}
