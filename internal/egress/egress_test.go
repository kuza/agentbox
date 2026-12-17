package egress

import (
	"strings"
	"testing"
)

// The groups run through the start in tests/run.sh. These tests are a
// help for the work on this package.

func TestHostOK(t *testing.T) {
	for _, h := range []string{"a.example", "A.Example", ".x.example", "x:1", "x.example:65535", "a-b.c"} {
		if !HostOK(h) {
			t.Errorf("HostOK(%q) = false", h)
		}
	}
	for _, h := range []string{"x:0", "x:65536", "x:099", "x_y", "*.x", "-a.b", "a-.b", "x:443/p", "a b", "", "\u212aexample.com", "\u0130x.example"} {
		if HostOK(h) {
			t.Errorf("HostOK(%q) = true", h)
		}
	}
}

func TestConf(t *testing.T) {
	got := Conf([]string{"a.example", "m.test:9000", "a.example", "n.test:8080"})
	want := "acl allowed dstdomain .invalid\nacl allowed dstdomain a.example\n" +
		"acl ab_host_1 dstdomain m.test\nacl ab_port_1 port 9000\nhttp_access allow ab_host_1 ab_port_1\n" +
		"acl ab_host_2 dstdomain n.test\nacl ab_port_2 port 8080\nhttp_access allow ab_host_2 ab_port_2\n"
	if !strings.HasSuffix(got, want) {
		t.Errorf("Conf =\n%s", got)
	}
}
