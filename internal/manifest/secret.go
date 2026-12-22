package manifest

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"slices"
	"strings"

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
//   - A Secret with base64 gives the base64 text of its pattern.
//   - A Secret with hook = true gives a HookFailure problem and no value:
//     the step secret_value comes with a later ticket. In format 2, a
//     Secret that the Module does not have gives a problem too.
//   - Else the value is the typed value.
//
// Here no code of the Module runs, so p is not checked yet. Before the step
// secret_value runs, StoredSecret must check p with Allowed. The caller
// still gives the proof that it has: consent.None() for a Module that is
// not from git.
func (e *Engine) StoredSecret(ctx context.Context, m *Module, s Settings, secret string, typed []byte, p consent.Proof) ([]byte, []Problem, error) {
	if m.hasCode {
		return nil, nil, ErrScript
	}
	v := e.View(ctx, m, s, Where{})
	if v.Status() > 1 {
		return nil, v.Problems, nil
	}
	if m.f2 == nil {
		return typed, nil, nil
	}
	k, ok := v.secretKey[secret]
	if !ok || slices.Contains(m.ownSecrets, secret) || secret == m.callerSecret {
		return nil, []Problem{{Code: "unknown-secret", Key: secret, Kind: Setting, Effect: TakeAway,
			Text: fmt.Sprintf("the module '%s' has no secret '%s' that you can type (unknown-secret)", m.name, secret)}}, nil
	}
	if m.v["secrets."+k+".hook"] == "1" {
		return nil, []Problem{{Code: "hook-failure", Key: string(StepSecretValue), Kind: HookFailure, Effect: Keep,
			Text: "this agentbox cannot run the hook that makes this secret yet (hook-failure)"}}, nil
	}
	if pattern, ok := m.v["secrets."+k+".base64"]; ok {
		text, _ := base64Text(pattern, string(typed))
		return []byte(base64.StdEncoding.EncodeToString([]byte(text))), nil, nil
	}
	return typed, nil, nil
}

// base64Text puts the typed value into the pattern of the transform base64.
// ok is false when the pattern does not have {value} one time, or has
// another substitution.
func base64Text(pattern, typed string) (text string, ok bool) {
	var b strings.Builder
	n := 0
	for _, tok := range tokens(pattern) {
		switch {
		case tok.literal:
			b.WriteString(tok.text)
		case tok.text == "{{" || tok.text == "}}":
			b.WriteString(tok.text[:1])
		case tok.text == "{value}":
			n++
			b.WriteString(typed)
		default:
			return "", false
		}
	}
	return b.String(), n == 1
}
