package toml

import (
	"fmt"
	"strings"
)

// The rule for terminal control characters (terminal_text), for the
// reader and the writer of the conversion. agentbox v0.5.0 had it in
// lib/terminal_text.py. mcp_shown_into (lib/mcp.sh) has the same rule in
// bash. A terminal control character can change the terminal or hide
// text:
//
//	C0     U+0000 to U+001F
//	DEL    U+007F
//	C1     U+0080 to U+009F
//	bidi   the bidirectional marks: U+061C, U+200E, U+200F, U+202A to
//	       U+202E, U+2066 to U+2069
//
// A value with such a character is refused. A message shows each one in
// its visible form: \x1b for C0, DEL and C1, <U+202E> for a bidirectional
// mark.

// isControl is true for a terminal control character. newline: a newline
// is allowed.
func isControl(r rune, newline bool) bool {
	if newline && r == '\n' {
		return false
	}
	switch {
	case r < 0x20, r >= 0x7f && r <= 0x9f:
		return true
	case r == 0x061c, r == 0x200e, r == 0x200f:
		return true
	case r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069:
		return true
	}
	return false
}

// firstControl gives the first terminal control character of s.
func firstControl(s string, newline bool) (rune, bool) {
	for _, r := range s {
		if isControl(r, newline) {
			return r, true
		}
	}
	return 0, false
}

// shown gives s with each terminal control character in its visible form,
// also a newline and a tab: the text stays on one line.
func shown(s string) string {
	var b strings.Builder
	for _, r := range s {
		switch {
		case !isControl(r, false):
			b.WriteRune(r)
		case r < 0x100:
			fmt.Fprintf(&b, "\\x%02x", r)
		default:
			fmt.Fprintf(&b, "<U+%04X>", r)
		}
	}
	return b.String()
}
