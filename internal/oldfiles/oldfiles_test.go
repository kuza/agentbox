package oldfiles

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The conversion runs through convert_old_files (lib/convert.sh) in
// tests/run.sh (test_convert_* and test_old_files_*). These tests are a
// help for the work on this package.

func places(t *testing.T) Places {
	t.Helper()
	home := t.TempDir()
	return Places{
		SchemaDir:  filepath.Join("..", "..", "lib", "toml-schema"),
		Home:       home,
		ConfigOld:  home + "/config.env",
		Config:     home + "/config.toml",
		UserEnvDir: home + "/env",
		EgressDir:  home + "/egress.local.d",
		SkillsDir:  home + "/skills.local.d",
		PiDir:      home + "/pi-extensions.local.d",
	}
}

func write(t *testing.T, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o640); err != nil {
		t.Fatal(err)
	}
}

func TestConvertOnceAndKeepYours(t *testing.T) {
	p := places(t)
	write(t, p.EgressDir+"/a.conf", "a.example\n")
	write(t, p.EgressDir+"/b.conf", "b.example\n")
	write(t, p.EgressDir+"/b.toml", "hosts = [\"mine.example\"]\n")
	write(t, p.EgressDir+"/.c.conf", "c.example\n")
	msgs, st, err := Convert(p)
	if err != nil {
		t.Fatal(err)
	}
	text := ""
	for _, m := range msgs {
		text += m.Kind + " " + m.Text + "\n"
	}
	for _, want := range []string{"say   " + p.EgressDir + "/a.conf -> a.toml\n", "say   " + p.EgressDir + "/b.conf: not converted, " + p.EgressDir + "/b.toml is there\n"} {
		if !strings.Contains(text, want) {
			t.Errorf("messages lack %q:\n%s", want, text)
		}
	}
	list, _ := os.ReadFile(p.Home + "/converted.list")
	if got, want := string(list), p.EgressDir+"/a.conf\nkept "+p.EgressDir+"/b.conf\n"; got != want {
		t.Errorf("list %q, want %q", got, want)
	}
	if st.Listed[p.EgressDir+"/a.conf"] != Converted || st.Listed[p.EgressDir+"/b.conf"] != Kept || len(st.Found) != 2 {
		t.Errorf("state %+v", st)
	}
	if st.Partial || st.EnvDir != p.UserEnvDir {
		t.Errorf("env dir %q, partial %v", st.EnvDir, st.Partial)
	}
	info, err := os.Stat(p.EgressDir + "/a.toml")
	if err != nil || info.Mode().Perm() != 0o640 {
		t.Errorf("a.toml: %v, %v", info, err)
	}
	// The second run converts nothing.
	msgs, _, err = Convert(p)
	if err != nil || len(msgs) != 0 {
		t.Errorf("second run: %v, %q", err, msgs)
	}
}

func TestConvertFailedSettingsLeavesEnvDirUnknown(t *testing.T) {
	p := places(t)
	write(t, p.ConfigOld, "AB_GO_VERSION=1.2\xff\n")
	write(t, p.UserEnvDir+"/repo.conf", "AB_FORWARD=db=db.example:5432\n")
	msgs, st, err := Convert(p)
	if err != nil {
		t.Fatal(err)
	}
	if !st.Partial || st.EnvDir != "" {
		t.Errorf("partial %v, env dir %q", st.Partial, st.EnvDir)
	}
	if _, err := os.Stat(p.UserEnvDir + "/repo.toml"); err == nil {
		t.Error("step 2 ran after step 1 failed")
	}
	if len(msgs) == 0 || msgs[0].Kind != Warning || !strings.Contains(msgs[0].Text, "not valid UTF-8") {
		t.Errorf("messages %q", msgs)
	}
}

func TestListLastLineNeedsNewline(t *testing.T) {
	p := places(t)
	write(t, p.Home+"/converted.list", "/a.c\x00onf\nkept /b.conf\n/c.conf")
	_, st, err := Convert(p)
	if err != nil {
		t.Fatal(err)
	}
	if len(st.Listed) != 2 || st.Listed["/a.conf"] != Converted || st.Listed["/b.conf"] != Kept {
		t.Errorf("listed %q", st.Listed)
	}
}

func TestFullPathIsRealpathM(t *testing.T) {
	d := t.TempDir()
	if err := os.MkdirAll(d+"/a/b", 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(d+"/a/b", d+"/lnk"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(d+"/nowhere/x", d+"/dangle"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(d+"/nl\n", 0o700); err != nil {
		t.Fatal(err)
	}
	for in, want := range map[string]string{
		d + "/lnk/../envx": d + "/a/envx",
		d + "/dangle":      d + "/nowhere/x",
		// $(...) of bash removes each new line at the end.
		d + "/nl\n": d + "/nl",
	} {
		if got, err := fullPath(in); err != nil || got != want {
			t.Errorf("fullPath(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
}
