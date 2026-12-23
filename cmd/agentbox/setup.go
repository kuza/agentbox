package main

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"

	"github.com/kuza/agentbox/internal/gitsource"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/oldfiles"
	"github.com/kuza/agentbox/internal/release"
	"github.com/kuza/agentbox/internal/setupmenu"
	"github.com/kuza/agentbox/internal/sources"
)

// runSetup runs "agentbox setup": the line menu of config.toml
// (internal/setupmenu). First it converts the old files of v0.1.x, as each
// start does. The menu holds no use lock. The code of a Script module runs
// in bash (lib/setup-helper.sh).
func runSetup() int {
	_, root, err := paths()
	if err != nil {
		fmt.Fprintf(os.Stderr, "agentbox: error: %v\n", err)
		return 2
	}
	// As each command of an installed version (runRelease).
	release.NewEnv(root, os.Stdin, os.Stdout, os.Stderr).SyncAtStart()
	ignoreInherited(os.Environ())

	home := sources.Home()
	abConfig := os.Getenv("AB_CONFIG")
	config, configOld := configFiles(home, abConfig)
	p := setupmenu.Paths{
		Places: setupmenu.Places{
			SchemaDir:     filepath.Join(root, "lib", "toml-schema"),
			Home:          home,
			EgressDefault: "anthropic openai pypi go",
			Skills:        []string{filepath.Join(home, "skills.local.d"), filepath.Join(root, "skills.d")},
			PiExtensions:  []string{filepath.Join(home, "pi-extensions.local.d"), filepath.Join(root, "pi-extensions.d")},
			Egress:        []string{filepath.Join(home, "egress.local.d"), filepath.Join(root, "egress.d")},
		},
		ScriptDir:  root,
		ConfigFile: config,
		ConfigOld:  configOld,
		ABConfig:   abConfig,
	}
	envDir, envSet := os.LookupEnv("AB_ENV_DIR")
	messages, state, err := oldfiles.Convert(oldfiles.Places{
		SchemaDir: p.SchemaDir, Home: home, ConfigOld: p.ConfigOld, Config: config, ABConfig: abConfig,
		EnvDirSet: envSet, EnvDir: envDir,
		UserEnvDir: filepath.Join(home, "env"), EgressDir: filepath.Join(home, "egress.local.d"),
		SkillsDir: filepath.Join(home, "skills.local.d"), PiDir: filepath.Join(home, "pi-extensions.local.d"),
	})
	for _, m := range messages {
		if m.Kind == oldfiles.Warning {
			fmt.Fprintf(os.Stderr, "agentbox: warning: %s\n", m.Text)
		} else {
			fmt.Fprintln(os.Stderr, m.Text)
		}
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: the conversion of your files to TOML: %v\n", err)
		return 2
	}
	helper := filepath.Join(root, "lib", "setup-helper.sh")
	ports := setupmenu.Ports{
		Secrets: podmanSecrets{},
		Script:  bashScript{helper: helper},
		Allow: func(name, abMCP string) int {
			return setupAllow(root, home, name, abMCP)
		},
	}
	return setupmenu.NewMenu(p, ports, state, setupmenu.FDReader{FD: 0}, os.Stdout, os.Stderr).Run()
}

// configFiles gives the settings file (CONFIG_FILE of lib/config.sh), and
// the settings file of v0.1.x next to it (CONFIG_OLD_FILE). The settings
// file is config.toml in AB_HOME, or the file of AB_CONFIG. For a .env file
// of v0.1.x, it is the TOML file next to it.
func configFiles(home, abConfig string) (config, old string) {
	config = abConfig
	if config == "" {
		config = filepath.Join(home, "config.toml")
	}
	if c, ok := strings.CutSuffix(config, ".env"); ok {
		config = c + ".toml"
	}
	return config, strings.TrimSuffix(config, ".toml") + ".env"
}

// setupAllow runs the item "a" of the Module from git <name> in this
// process (gitsource.Sync.Allow). The environment gives the settings of a
// start. After a signal, it writes "agentbox: stopped" and gives the
// status of the signal.
func setupAllow(root, home, name, abMCP string) int {
	s := gitsource.New(home, root, os.Stdout, os.Stderr)
	s.ABMCP = abMCP
	s.CheckUpdates = os.Getenv("AB_CHECK_UPDATES")
	s.UpdateEvery = os.Getenv("AB_UPDATE_EVERY")
	s.Upgrade = os.Getenv("AB_UPGRADE")
	s.Warner.File = os.Getenv("AB_WARNINGS_FILE")
	stop := s.Watch()
	s.Allow(name)
	stop()
	if sig := s.Signal(); sig != 0 {
		fmt.Fprintln(os.Stderr, "agentbox: stopped")
		return sig
	}
	return 0
}

// podmanSecrets is the port to the Podman Secrets (secret_ids_read and
// secret_store of lib/sidecars.sh).
type podmanSecrets struct{}

func (podmanSecrets) List() (map[string]bool, error) {
	out, err := exec.Command("podman", "secret", "ls", "--format", "{{.Name}} {{.ID}}").Output()
	if err != nil {
		return nil, err
	}
	names := map[string]bool{}
	for _, line := range strings.Split(string(out), "\n") {
		if f := strings.Fields(line); len(f) > 0 {
			names[f[0]] = true
		}
	}
	return names, nil
}

// Store creates the Secret, or replaces it. --replace came with podman
// 4.7. Before, the old Secret goes first. Only for a Secret that exists:
// podman 4.7 to 4.9 fail --replace on a new name.
func (podmanSecrets) Store(name string, value []byte) error {
	create := func(args ...string) error {
		cmd := exec.Command("podman", append([]string{"secret", "create"}, args...)...)
		cmd.Stdin = bytes.NewReader(value)
		cmd.Stdout = io.Discard
		cmd.Stderr = os.Stderr
		return cmd.Run()
	}
	if exec.Command("podman", "secret", "inspect", name).Run() == nil && createHasReplace() {
		return create("--replace", name, "-")
	}
	_ = exec.Command("podman", "secret", "rm", name).Run()
	return create(name, "-")
}

func createHasReplace() bool {
	out, _ := exec.Command("podman", "secret", "create", "--help").Output()
	return bytes.Contains(out, []byte("--replace"))
}

// bashScript runs the code of a Script module through lib/setup-helper.sh.
type bashScript struct{ helper string }

// command gives the bash command of the helper. The helper gets the path
// of this binary in AGENTBOX_BINARY, as the bash scripts get it from
// delegate (main.go). Thus it does not start the launcher again.
func (b bashScript) command(args ...string) *exec.Cmd {
	cmd := exec.Command("bash", append([]string{b.helper}, args...)...)
	env := withoutVars(os.Environ(), sigIgnEnv, rootEnv, binaryEnv)
	if exe, err := os.Executable(); err == nil {
		env = append(env, binaryEnv+"="+exe)
	}
	cmd.Env = env
	return cmd
}

// settingsInput gives the Settings for the helper: NUL records of two
// fields, the key and the value, in the order of the keys.
func settingsInput(s manifest.Settings) []byte {
	keys := make([]string, 0, len(s))
	for k := range s {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var b bytes.Buffer
	for _, k := range keys {
		fmt.Fprintf(&b, "%s\x00%s\x00", k, s[k].Text)
	}
	return b.Bytes()
}

func (b bashScript) Check(name string, places []string, s manifest.Settings) string {
	cmd := b.command(append([]string{"check", name}, places...)...)
	cmd.Stdin = bytes.NewReader(settingsInput(s))
	out, _ := cmd.Output()
	line, _, _ := strings.Cut(string(out), "\n")
	return line
}

func (b bashScript) SecretValue(name string, places []string, secret, typed string, s manifest.Settings) (string, bool) {
	cmd := b.command(append([]string{"secret-value", name, secret}, places...)...)
	cmd.Stdin = bytes.NewReader(append([]byte(typed+"\x00"), settingsInput(s)...))
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		return "", false
	}
	// As $(...) of bash: each new line at the end goes.
	return strings.TrimRight(string(out), "\n"), true
}
