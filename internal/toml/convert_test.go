package toml

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The conversion runs through "agentbox internal convert-old-files" in
// tests/run.sh (test_convert_*). These tests are a help for the work on
// this package. The expected results are those of lib/toml-writer.py of
// agentbox v0.5.0.

func convertOld(t *testing.T, kind, form, old string) (*Conversion, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "old.conf")
	if err := os.WriteFile(path, []byte(old), 0o600); err != nil {
		t.Fatal(err)
	}
	c, err := ConvertOld(filepath.Join("..", "..", "lib", "toml-schema", kind+".toml"), form, path)
	if err != nil {
		t.Fatal(err)
	}
	return c, path
}

func checkConversion(t *testing.T, c *Conversion, path, out string, messages ...string) {
	t.Helper()
	if got := string(c.Out); got != out {
		t.Errorf("out:\n%s\nwant:\n%s", got, out)
	}
	for i := range messages {
		messages[i] = path + ":" + messages[i]
	}
	if got, want := strings.Join(c.Messages, "\n"), strings.Join(messages, "\n"); got != want {
		t.Errorf("messages:\n%s\nwant:\n%s", got, want)
	}
	if c.Failed != (out == "") {
		t.Errorf("failed %v", c.Failed)
	}
}

func TestConvertHostsKeepsComments(t *testing.T) {
	c, path := convertOld(t, "egress-group", "hosts",
		"# my mirror\n\nMirror.example  # the index\n# files\nfiles.mirror.example:8443\n")
	checkConversion(t, c, path, `# my mirror

hosts = [
  "Mirror.example",  # the index
  # files
  "files.mirror.example:8443",
]
`)
}

func TestConvertHostsErrors(t *testing.T) {
	c, path := convertOld(t, "egress-group", "hosts", "a.example\nb,c.example\nd\xff.example\none two\n")
	checkConversion(t, c, path, "",
		"2: 'b,c.example': an item of a list cannot hold a comma",
		"3: not valid UTF-8",
		"4: one host per line")
}

func TestConvertSourceLastKeyWins(t *testing.T) {
	c, path := convertOld(t, "skill-source", "source",
		"url=\"https://x\" # note\nREF=v1\nref=v2\nONLY=a b,c\nFOO=1\n")
	checkConversion(t, c, path, `url = "https://x"  # note
# REF=v1
ref = "v2"
only = ["a", "b", "c"]
# FOO=1
`,
		"2: 'ref' again on line 3, kept as a comment",
		"5: unknown key 'FOO', kept as a comment")
}

func TestConvertSourceRequiredKey(t *testing.T) {
	c, path := convertOld(t, "skill-source", "source", "# no url\n")
	checkConversion(t, c, path, "", "1: the key 'URL' is missing")
}

func TestConvertKeysTypesAndComments(t *testing.T) {
	c, path := convertOld(t, "config", "keys",
		"AB_MCP=github, grafana # mine\nAB_TRIVY=yes\nAB_UPDATE_EVERY=010\nexport GH_OWNERS=\"a‎\"\n"+
			"AB_MCP=x\nZ\xe2\x80 \xed\xa0\x80\n# c\x1b\n")
	checkConversion(t, c, path, `AB_MCP = ["github", "grafana"]  # mine
# AB_TRIVY=yes
AB_UPDATE_EVERY = 10
# GH_OWNERS="a`+"‎"+`"
# AB_MCP=x
# Z`+"� ���"+`
# c?
`,
		"2: a value that is not 0 or 1 of 'AB_TRIVY', kept as a comment",
		"4: the control character <U+200E> in the value of 'GH_OWNERS', kept as a comment",
		"5: second time 'AB_MCP', kept as a comment",
		"6: not KEY=VALUE, kept as a comment")
}

func TestConvertCannotRead(t *testing.T) {
	path := filepath.Join(t.TempDir(), "missing.conf")
	c, err := ConvertOld(filepath.Join("..", "..", "lib", "toml-schema", "config.toml"), "keys", path)
	if err != nil {
		t.Fatal(err)
	}
	checkConversion(t, c, path, "", "1: cannot read the file: No such file or directory")
}

func TestConvertUnknownForm(t *testing.T) {
	if _, err := ConvertOld(filepath.Join("..", "..", "lib", "toml-schema", "config.toml"), "ini", "x"); err == nil {
		t.Fatal("no error for an unknown form")
	}
}
