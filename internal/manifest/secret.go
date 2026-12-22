package manifest

import (
	"context"
	"errors"

	"github.com/kuza/agentbox/internal/consent"
)

// ErrScript is the result of StoredSecret for a Module with an mcp.sh: its
// mcp_secret_value can make the Secret, and that code runs only in bash.
// The caller uses the bash path (lib/setup-helper.sh) until Script modules
// stop loading.
var ErrScript = errors.New("the mcp.sh of the module makes its secrets in bash")

// StoredSecret turns the typed value of the Secret <secret> into the
// value to store. It never caches and never logs the value.
//
//   - A Module with an mcp.sh gives ErrScript.
//   - Settings that make the Module broken (status 2 of View) give the
//     problems and no value.
//   - Else the value is the typed value: format 1 has no transform and no
//     secret-value Hook.
//
// The transforms and the secret-value Hook of format 2 come with later
// tickets. The Hook runs code of the Module: before it runs, StoredSecret
// must check the Consent proof p with Allowed. Here no code of the Module
// runs, so p is not checked yet. The caller still gives the proof that it
// has: consent.None() for a Module that is not from git.
func (e *Engine) StoredSecret(ctx context.Context, m *Module, s Settings, secret string, typed []byte, p consent.Proof) ([]byte, []Problem, error) {
	if m.hasCode {
		return nil, nil, ErrScript
	}
	if v := e.View(ctx, m, s, Where{}); v.Status() > 1 {
		return nil, v.Problems, nil
	}
	return typed, nil, nil
}
