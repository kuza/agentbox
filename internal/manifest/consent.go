package manifest

import "github.com/kuza/agentbox/internal/consent"

// NotAllowedText is the text of a Module from git with no Consent to its
// tree (mcp_bind, lib/mcp.sh).
const NotAllowedText = "it is not allowed yet; run agentbox setup to read it and allow it"

// Allowed checks the Consent proof p before code of the Module runs (Q43).
// Each call that runs code of the Module (a Hook, a Plan) must call it first.
// nil: the code can run. Else it gives a problem with the code
// no-consent, the kind Consent and the effect TakeAway. These proofs fail:
//   - the zero Proof{}, for each Module;
//   - for a Module from git: consent.None(), and a proof of another
//     owner key or of another tree than Tree();
//   - for a Module that is not from git: each proof except consent.None().
func (m *Module) Allowed(p consent.Proof) *Problem {
	if m.origin == Git {
		// The zero Proof and None have no owner key, so they fail here.
		if p.OwnerKey() == m.OwnerKey() && p.Tree() == m.Tree() {
			return nil
		}
		return noConsent(NotAllowedText)
	}
	if p.IsNone() {
		return nil
	}
	return noConsent("agentbox has no valid consent proof for the module '" + m.name + "' (a fault of agentbox)")
}

func noConsent(text string) *Problem {
	return &Problem{Code: "no-consent", Kind: Consent, Effect: TakeAway, Text: text}
}
