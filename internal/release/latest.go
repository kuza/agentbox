package release

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
)

// Latest is the newest release in the API.
type Latest struct {
	Tag    string
	TarURL string
	SigURL string
}

// latest gets the newest release of e.Repo from e.API with curl. It gives
// false when the API cannot give it, or when the release has no version
// tag, archive or signature.
func (e *Env) latest() (Latest, bool) {
	cmd := e.kids.Command("curl", "-fsSL", "--max-time", "20", e.API+"/repos/"+e.Repo+"/releases/latest")
	out, err := e.kids.Output(cmd)
	if err != nil {
		return Latest{}, false
	}
	return parseLatest(out)
}

// parseLatest reads the answer of the API: the tag, and the URLs of the
// archive agentbox-<tag>.tar.gz and of its signature.
func parseLatest(answer []byte) (Latest, bool) {
	var r struct {
		TagName string `json:"tag_name"`
		Assets  []struct {
			URL string `json:"browser_download_url"`
		} `json:"assets"`
	}
	if err := json.Unmarshal(answer, &r); err != nil || !versionRE.MatchString(r.TagName) {
		return Latest{}, false
	}
	l := Latest{Tag: r.TagName}
	name := "/agentbox-" + r.TagName + ".tar.gz"
	for _, a := range r.Assets {
		switch {
		case l.TarURL == "" && strings.Contains(a.URL, name) && !strings.HasSuffix(a.URL, ".sig"):
			l.TarURL = a.URL
		case l.SigURL == "" && strings.Contains(a.URL, name+".sig"):
			l.SigURL = a.URL
		}
	}
	return l, l.TarURL != "" && l.SigURL != ""
}

// download gets url into file with curl. Messages of curl go to stderr.
func (e *Env) download(url, file, maxTime string) bool {
	cmd := e.kids.Command("curl", "-fsSL", "--max-time", maxTime, "-o", file, url)
	cmd.Stderr = e.Stderr
	return e.kids.Run(cmd) == nil
}

// verify tells whether a key of the file signers signed the file tarball
// for agentbox releases, with the signature in the file sig.
func (e *Env) verify(tarball, sig, signers string) bool {
	find := e.kids.Command("ssh-keygen", "-Y", "find-principals", "-s", sig, "-f", signers)
	out, err := e.kids.Output(find)
	principal, _, _ := strings.Cut(string(out), "\n")
	if err != nil || principal == "" {
		return false
	}
	in, err := os.Open(tarball)
	if err != nil {
		return false
	}
	defer in.Close()
	verify := e.kids.Command("ssh-keygen", "-Y", "verify", "-f", signers, "-I", principal, "-n", Namespace, "-s", sig)
	verify.Stdin = in
	return e.kids.Run(verify) == nil
}

// trimNewlines removes the newlines at the end, as a command
// substitution of bash does.
func trimNewlines(b []byte) string {
	return string(bytes.TrimRight(b, "\n"))
}
