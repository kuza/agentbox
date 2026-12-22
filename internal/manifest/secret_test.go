package manifest

import (
	"context"
	"errors"
	"testing"
	"testing/fstest"

	"github.com/kuza/agentbox/internal/consent"
)

// StoredSecret: a Script module gives ErrScript, a Module of format 1
// gives the typed value, also at status 1, and Settings that make the
// Module broken give the problems and no value.
func TestStoredSecret(t *testing.T) {
	e := New(Deps{Host: OSHost{}})
	ctx := context.Background()
	data := `format = 1

[settings.TRACKER_URL]
required = true
check = "url"

[settings.TRACKER_SITES]
list = true
check = "url"

[secrets.tok]

[secrets."site_{item}"]
for_each = "TRACKER_SITES"
` + server
	m := load(t, fstest.MapFS{"module.toml": file(data)}, Local)
	// Status 1: TRACKER_URL is missing. You can type the token first.
	got, ps, err := e.StoredSecret(ctx, m, Settings{}, "tok", []byte("t-1"), consent.None())
	if err != nil || len(ps) != 0 || string(got) != "t-1" {
		t.Errorf("status 1: %q %+v %v", got, ps, err)
	}
	// Status 2: a list item that gives a bad secret name.
	got, ps, err = e.StoredSecret(ctx, m, Settings{"TRACKER_SITES": {Text: "https://a.example"}}, "tok", []byte("t-1"), consent.None())
	if err != nil || got != nil || len(ps) == 0 {
		t.Errorf("status 2: %q %+v %v", got, ps, err)
	}
	script := load(t, fstest.MapFS{"module.toml": file("format = 1\n[secrets.tok]\n" + server), "mcp.sh": file("mcp_secret_value() { :; }\n")}, Local)
	if _, _, err := e.StoredSecret(ctx, script, Settings{}, "tok", []byte("t-1"), consent.None()); !errors.Is(err, ErrScript) {
		t.Errorf("a Script module: %v, want ErrScript", err)
	}
}
