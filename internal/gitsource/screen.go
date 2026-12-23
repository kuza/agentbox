package gitsource

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
	"unsafe"

	"github.com/kuza/agentbox/internal/consent"
	"github.com/kuza/agentbox/internal/manifest"
	"github.com/kuza/agentbox/internal/sources"
)

// The consent screen and the update screen of a Module from git, and the
// prompt. Before ticket 21 they were mcp_git_screen and its functions in
// lib/mcp-git.sh. The text of the screens, the questions, the pager and the
// rules of the input did not change: tests/golden/screen-* has the bytes.

// screen shows the consent screen or the update screen of the pending
// version of <name>, and asks. The caller holds the write lock. m is the
// declared view of the pending version: pendingModule read it under the
// same lock. <old> is the tree of the installed version with a valid
// Consent, or empty. With <old>, the update screen shows. It needs the
// declared view of the installed version. The screen reads it first, also
// under the write lock. Then the write lock goes, so that other starts do
// not wait for the answer. <choices> is y/N/s, or y/N in the state "no consent". r is the
// pending record that the sync read.
//
// ok false: no screen, after a signal before the screen. After a signal
// during the screen or the prompt, ok is true, reply is empty, and the
// caller looks at the signal.
func (s *Sync) screen(name, old, choices string, r consent.Record, m *manifest.Module) (reply string, ok bool) {
	var inst consent.Record
	var oldItems []string
	why := ""
	if old != "" {
		inst, _ = consent.ReadRecord(s.record(name, old+".install"))
		// If the view of the installed version fails (a later agentbox can
		// have stricter rules), the summary shows each item of the update
		// as added.
		var readOK bool
		if oldItems, readOK = s.installedItems(name, old); !readOK {
			why = "agentbox cannot read the manifest of the installed version"
		}
	}
	s.asked = true
	if s.stopped() {
		return "", false
	}
	s.unlock()
	prompt := fmt.Sprintf("agentbox: allow module '%s'? [%s] ", name, choices)
	if old != "" {
		s.updateScreen(name, old, inst, r, m.Declared(), oldItems)
		if why != "" {
			fmt.Fprintf(s.Stderr, "agentbox: %s: the summary shows each item of the update as added\n", why)
		}
		prompt = fmt.Sprintf("agentbox: allow the update of module '%s'? [%s] ", name, choices)
	} else {
		s.consentScreen(name, r, m)
	}
	if choices == "y/N/s" {
		fmt.Fprintln(s.Stderr, "agentbox: s skips this version: no start asks again until a new version comes.")
	}
	flushInput()
	fmt.Fprint(s.Stderr, prompt)
	reply, stopped := s.readReply()
	if stopped {
		fmt.Fprintln(s.Stderr)
		return "", true
	}
	return reply, true
}

// installedItems gives the declared view of the installed version <tree>
// of <name> as items (viewItems). false: the Manifest cannot be read, or
// it has a problem.
func (s *Sync) installedItems(name, tree string) ([]string, bool) {
	dir := s.versionDir(name, tree)
	m, err := manifest.Load(os.DirFS(dir), manifest.Source{Name: name, Origin: manifest.Git, Dir: dir, SchemaDir: s.schemaDir()})
	if err != nil || len(m.Problems()) > 0 {
		return nil, false
	}
	items, _ := viewItems(m.Declared())
	return items, true
}

// consentScreen writes the consent screen of <name> to stderr. The origin
// comes from the pending record r. Then the screen shows the description,
// the servers, the egress hosts with their warnings, the secrets, the
// images, the code and the files. Each text from the Module goes through the rule of terminal text
// (shown). If the link of the Module exists, a line says that a yes
// replaces the installed version.
func (s *Sync) consentScreen(name string, r consent.Record, m *manifest.Module) {
	d := m.Declared()
	dir := bashQuote(s.pendingDir(name))
	b := []string{
		"",
		fmt.Sprintf("agentbox: MCP module '%s' from git asks for your consent:", name),
	}
	origin := "  origin:       " + shown(r["URL"], 200) + ", commit " + short(r["COMMIT"])
	if sub := shown(r["SUBDIR"], 200); sub != "" {
		origin += ", directory " + sub
	}
	b = append(b, origin)
	if desc := m.Description(); desc != "" {
		b = append(b, "  description:  "+shown(desc, 200))
	}
	b = append(b, "  servers:")
	for _, sv := range d.Servers {
		b = append(b, "    "+shown(sv.Name, 100)+": "+shown(sv.URL, 200)+serverMarks(sv))
	}
	if len(d.Egress) > 0 {
		b = append(b, "  egress hosts:")
	} else {
		b = append(b, "  egress hosts: none")
	}
	for _, e := range d.Egress {
		t, _ := egressLine(e)
		b = append(b, "    "+t)
	}
	b = append(b, "  secrets:      "+shownList(100, d.Secrets))
	if len(d.OwnSecrets) > 0 {
		b = append(b, "  own secrets:  "+shownList(100, d.OwnSecrets)+" (the code of the module makes them)")
	}
	b = append(b, "  images:       "+shownList(200, imageRefs(d)))
	if d.Code {
		b = append(b, "  code:         runs code on the host (mcp.sh), with your rights. Read it first: cat -v "+dir+"/mcp.sh")
	} else {
		b = append(b, "  code:         none (no mcp.sh)")
	}
	b = append(b, "  files:        "+dir)
	if isLink(s.linkDir() + "/" + name) {
		b = append(b, replacesLine(name))
	}
	fmt.Fprint(s.Stderr, strings.Join(b, "\n")+"\n")
}

// replacesLine is the warning of a yes that replaces an installed version.
func replacesLine(name string) string {
	return fmt.Sprintf("agentbox: a yes replaces the installed version now. A session that runs now loses the servers of module '%s' until you start that session again.", name)
}

// updateScreen writes the update screen of <name> to stderr. These are
// the arguments:
//   - old: the tree of the installed version;
//   - inst: its install record;
//   - r: the record of the pending version;
//   - d: the declared view of the pending version;
//   - oldItems: the declared view of the installed version (viewItems).
//
// The screen shows:
//   - the full change of module.toml (diff -u), with no colors, each line
//     whole and in its visible form;
//   - the two origins;
//   - the summary: the servers, egress hosts, secrets and images that the
//     update adds (+) or removes (-);
//   - the code, the pending directory and a command to read the change of
//     the files;
//   - the warning that a session that runs loses the servers of the Module.
//
// If the screen needs more rows than the terminal has, a pager shows it.
func (s *Sync) updateScreen(name, old string, inst, r consent.Record, d manifest.Declared, oldItems []string) {
	oldDir, pend := s.versionDir(name, old), s.pendingDir(name)
	items, notes := viewItems(d)
	b := []string{fmt.Sprintf("agentbox: an update of MCP module '%s' from git asks for your consent.", name)}
	cmd := exec.Command("diff", "-u", "--label", "installed/module.toml", "--label", "update/module.toml",
		"--", oldDir+"/module.toml", pend+"/module.toml")
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	out, err := cmd.Output()
	rc := 0
	var exit *exec.ExitError
	switch {
	case errors.As(err, &exit):
		rc = exit.ExitCode()
	case err != nil:
		rc = 2
	}
	switch rc {
	case 0:
		b = append(b, "  module.toml:  no change")
	case 1:
		b = append(b, "  the full change of module.toml:")
		// As the command substitution of bash: no NUL, and no newline at
		// the end.
		text := strings.TrimRight(strings.ReplaceAll(string(out), "\x00", ""), "\n")
		for _, x := range strings.Split(text, "\n") {
			b = append(b, "    "+shown(x, -1))
		}
	default:
		b = append(b, "  module.toml:  diff cannot compare the two files")
	}
	b = append(b, "  installed:    "+recordOrigin(inst), "  update:       "+recordOrigin(r))
	seen := map[string]string{}
	for _, x := range oldItems {
		seen[x] = "old"
	}
	var changes []string
	for _, x := range items {
		if _, ok := seen[x]; ok {
			seen[x] = "both"
			continue
		}
		line := "    + " + shown(x, 300)
		if n := notes[x]; n != "" {
			line += ": " + n
		}
		changes = append(changes, line)
	}
	for _, x := range oldItems {
		if seen[x] == "old" {
			changes = append(changes, "    - "+shown(x, 300))
		}
	}
	if len(changes) > 0 {
		b = append(b, "  what the update adds (+) and removes (-):")
		b = append(b, changes...)
	} else {
		b = append(b, "  what the update adds and removes: no server, egress host, secret or image")
	}
	if d.Code {
		code := "runs code on the host (mcp.sh), with your rights"
		if !sources.IsFile(oldDir + "/mcp.sh") {
			code += " (new)"
		}
		b = append(b, "  code:         "+code)
	} else {
		b = append(b, "  code:         none (no mcp.sh)")
	}
	qo, qp := bashQuote(oldDir), bashQuote(pend)
	b = append(b, "  files:        "+qp,
		"  read the change of the files first: diff -ru "+qo+" "+qp+" | cat -v",
		replacesLine(name))
	fmt.Fprintln(s.Stderr)
	s.pager(b)
}

// recordOrigin gives the origin of a record as the screens show it: the
// URL, the short commit and the directory.
func recordOrigin(r consent.Record) string {
	t := shown(r["URL"], 200)
	if c := r["COMMIT"]; idRE.MatchString(c) {
		t += ", commit " + c[:7]
	}
	if sub := shown(r["SUBDIR"], 200); sub != "" {
		t += ", directory " + sub
	}
	return t
}

// serverMarks gives the marks of a server after its URL: for_each and the
// caller token.
func serverMarks(sv manifest.DeclaredServer) string {
	t := ""
	if sv.ForEach != "" {
		t += " (one server for each item of " + sv.ForEach + ")"
	}
	if sv.Caller {
		t += " (with a caller token)"
	}
	return t
}

// imageRefs gives the references of the images.
func imageRefs(d manifest.Declared) []string {
	refs := make([]string, 0, len(d.Images))
	for _, img := range d.Images {
		refs = append(refs, img.Ref)
	}
	return refs
}

// shownList gives the visible form of each text, with a space between
// them. Each text has at most max characters, and "..." after a cut. No
// text gives "none".
func shownList(max int, texts []string) string {
	if len(texts) == 0 {
		return "none"
	}
	list := make([]string, 0, len(texts))
	for _, t := range texts {
		list = append(list, shown(t, max))
	}
	return strings.Join(list, " ")
}

// egressLine gives the egress host e as the screens show it, with its
// warnings (t), and the warnings only (n), or "".
func egressLine(e manifest.DeclaredEgress) (t, n string) {
	h := shown(e.Host, 200)
	var marks []string
	if len(e.From) > 0 {
		marks = append(marks, "from setting "+strings.Join(e.From, ", ")+": the value of the setting gives the host and the port")
	}
	for _, w := range e.Warnings {
		switch w {
		case "domain":
			u := strings.TrimPrefix(h, ".")
			if i := strings.IndexByte(u, ':'); i >= 0 {
				u = u[:i]
			}
			marks = append(marks, "allows each host under "+u)
		case "ip":
			marks = append(marks, "an IP address")
		case "port":
			marks = append(marks, "port "+h[strings.LastIndexByte(h, ':')+1:]+", not 443")
		}
	}
	t = h
	if len(marks) > 0 {
		n = strings.Join(marks, "; ")
		t += ": " + n
	}
	return t, n
}

// viewItems gives the declared view as items for the summary of the
// update screen: "server <name>: <url>", "egress host <host>", "secret
// <name>" and "image <reference>". The text is raw: the screen makes it
// visible. notes has the warnings of each egress host (egressLine), by
// the item.
func viewItems(d manifest.Declared) (items []string, notes map[string]string) {
	notes = map[string]string{}
	for _, sv := range d.Servers {
		items = append(items, "server "+sv.Name+": "+sv.URL+serverMarks(sv))
	}
	for _, e := range d.Egress {
		x := "egress host " + e.Host
		items = append(items, x)
		_, notes[x] = egressLine(e)
	}
	for _, x := range d.Secrets {
		items = append(items, "secret "+x)
	}
	for _, x := range d.OwnSecrets {
		items = append(items, "secret "+x)
	}
	for _, x := range imageRefs(d) {
		items = append(items, "image "+x)
	}
	return items, notes
}

// --- The terminal ------------------------------------------------------------

// The prompt of the pager: how to end it.
const pagerPrompt = "-Psagentbox -- press q to end this screen, then answer the question"

// pager writes the lines to stderr. The lines are in their visible form
// already. If they need more rows than the terminal of stdin has, a pager
// shows them. A long line needs more than one row: the terminal wraps it.
// The pager is less with these options:
//   - -X: the text stays on the terminal after the pager ends.
//   - -K: Ctrl-C ends the pager. The sync also gets Ctrl-C, so the start
//     stops (status 130).
//   - -P: the prompt of less says how to end it (q).
//
// The pager gets no -R. Each LESS* variable of the environment goes, and
// the sync sets only LESSSECURE, the lesskey files (/dev/null) and
// LESSHISTFILE. LESSSECURE stops the commands of less that run a program.
// A signal of the sync ends the pager at once (SIGTERM).
func (s *Sync) pager(lines []string) {
	text := strings.Join(lines, "\n") + "\n"
	rows, cols := winSize(0)
	need := 2
	if rows > 0 && cols > 0 {
		for _, x := range lines {
			if n := utf8.RuneCountInString(x); n > cols {
				need += (n + cols - 1) / cols
			} else {
				need++
			}
		}
	}
	less, err := exec.LookPath("less")
	if rows <= 0 || need <= rows || err != nil {
		fmt.Fprint(s.Stderr, text)
		return
	}
	cmd := exec.Command(less, "-K", "-X", pagerPrompt)
	cmd.Stdin = strings.NewReader(text)
	cmd.Stdout = s.Stderr
	cmd.Stderr = s.Stderr
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, "LESS") {
			cmd.Env = append(cmd.Env, kv)
		}
	}
	cmd.Env = append(cmd.Env, "LESSSECURE=1", "LESSKEY=/dev/null", "LESSKEY_SYSTEM=/dev/null", "LESSKEYIN=/dev/null",
		"LESSKEYIN_SYSTEM=/dev/null", "LESSHISTFILE=-")
	if err := cmd.Start(); err != nil {
		fmt.Fprint(s.Stderr, text)
		return
	}
	done := make(chan struct{})
	go func() {
		_ = cmd.Wait()
		close(done)
	}()
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	killed := false
	for {
		select {
		case <-done:
			return
		case <-tick.C:
			if !killed && s.stopped() {
				_ = cmd.Process.Signal(syscall.SIGTERM)
				killed = true
			}
		}
	}
}

// winSize gives the rows and the columns of the terminal of fd (stty
// size). 0, 0: fd is not a terminal.
func winSize(fd uintptr) (rows, cols int) {
	var ws struct{ Row, Col, X, Y uint16 }
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, syscall.TIOCGWINSZ, uintptr(unsafe.Pointer(&ws))); errno != 0 {
		return 0, 0
	}
	return int(ws.Row), int(ws.Col)
}

// waitInput waits at most d until stdin has input, or its end. false: the
// time ran out, or a signal came.
func waitInput(d time.Duration) bool {
	var fds syscall.FdSet
	fds.Bits[0] = 1 // fd 0
	tv := syscall.NsecToTimeval(d.Nanoseconds())
	n, err := syscall.Select(1, &fds, nil, nil, &tv)
	if errors.Is(err, syscall.EBADF) {
		// No stdin: the read gives the end.
		return true
	}
	return err == nil && n > 0
}

// readByte reads one byte of stdin. false: the end of the input or an
// error. again: try again (EINTR or EAGAIN).
func readByte() (b byte, ok, again bool) {
	var buf [1]byte
	n, err := syscall.Read(0, buf[:])
	switch {
	case n == 1:
		return buf[0], true, false
	case errors.Is(err, syscall.EINTR), errors.Is(err, syscall.EAGAIN):
		return 0, false, true
	}
	return 0, false, false
}

// readReply reads one line of stdin, as read -r of bash. It reads one
// byte at a time. Thus the rest of a piped input stays for agentbox setup.
// NUL bytes go. It looks for a signal each 0.1 seconds. stopped true: a
// signal came.
func (s *Sync) readReply() (reply string, stopped bool) {
	var b []byte
	for {
		if s.stopped() {
			return "", true
		}
		if !waitInput(100 * time.Millisecond) {
			continue
		}
		c, ok, again := readByte()
		switch {
		case again:
			continue
		case !ok, c == '\n':
			return string(b), false
		case c != 0:
			b = append(b, c)
		}
	}
}

// tcsetsw is the ioctl TCSETSW of Linux: set the terminal modes after the
// output is written (tcsetattr with TCSADRAIN, as bash does).
const tcsetsw = 0x5403

// flushInput removes what the terminal has in its input now, so that a
// line that you typed before a question cannot answer it. Nothing to do
// when stdin is not a terminal: piped input to agentbox setup holds the
// answer already. The flush works as read -s -n 4096 -t 0.05 of bash in a
// loop. The terminal has no echo and no line mode during the flush. Each
// read takes one line or 4096 bytes in 0.05 seconds. A read that times
// out ends the flush.
func flushInput() {
	var saved syscall.Termios
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, 0, syscall.TCGETS, uintptr(unsafe.Pointer(&saved))); errno != 0 {
		return
	}
	raw := saved
	raw.Lflag &^= syscall.ICANON | syscall.ECHO | syscall.ECHOK | syscall.ECHONL
	raw.Cc[syscall.VMIN] = 1
	raw.Cc[syscall.VTIME] = 0
	syscall.Syscall(syscall.SYS_IOCTL, 0, tcsetsw, uintptr(unsafe.Pointer(&raw)))
	defer syscall.Syscall(syscall.SYS_IOCTL, 0, tcsetsw, uintptr(unsafe.Pointer(&saved)))
	for {
		end := time.Now().Add(50 * time.Millisecond)
		for got := 0; ; {
			left := time.Until(end)
			if left <= 0 || !waitInput(left) {
				return
			}
			c, ok, again := readByte()
			if again {
				continue
			}
			if !ok {
				return
			}
			if got++; c == '\n' || got == 4096 {
				break
			}
		}
	}
}

// bashQuote gives s in the form of printf %q of bash. An empty text gives
// two single quotes. A text with a control character or a byte that is not
// UTF-8 gives the $'...' form. Else a backslash goes before each special
// character. In a locale that is not UTF-8, each byte from 0x80 up also
// gives the $'...' form, as in bash.
func bashQuote(s string) string {
	if s == "" {
		return "''"
	}
	u := utf8Locale()
	for i := 0; i < len(s); {
		r, size := utf8.DecodeRuneInString(s[i:])
		if r < 0x20 || r == 0x7f || (r >= 0x80 && (!u || r == utf8.RuneError && size == 1 || r <= 0x9f)) {
			return ansiQuote(s, u)
		}
		i += size
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case strings.IndexByte(" !\"$&'()*,;<>?[\\]^`{|}\t\n", c) >= 0,
			c == '#' && i == 0,
			c == '~' && (i == 0 || s[i-1] == '=' || s[i-1] == ':'):
			b.WriteByte('\\')
		}
		b.WriteByte(c)
	}
	return b.String()
}

// ansiQuote gives s in the $'...' form of bash.
func ansiQuote(s string, u bool) string {
	var b strings.Builder
	b.WriteString("$'")
	for i := 0; i < len(s); {
		r, size := utf8.DecodeRuneInString(s[i:])
		if u && r >= 0xa0 && !(r == utf8.RuneError && size == 1) {
			b.WriteString(s[i : i+size])
			i += size
			continue
		}
		c := s[i]
		switch c {
		case '\a':
			b.WriteString(`\a`)
		case '\b':
			b.WriteString(`\b`)
		case '\t':
			b.WriteString(`\t`)
		case '\n':
			b.WriteString(`\n`)
		case '\v':
			b.WriteString(`\v`)
		case '\f':
			b.WriteString(`\f`)
		case '\r':
			b.WriteString(`\r`)
		case 0x1b:
			b.WriteString(`\E`)
		case '\'':
			b.WriteString(`\'`)
		case '\\':
			b.WriteString(`\\`)
		default:
			if c < 0x20 || c >= 0x7f {
				fmt.Fprintf(&b, "\\%03o", c)
			} else {
				b.WriteByte(c)
			}
		}
		i++
	}
	b.WriteString("'")
	return b.String()
}

// utf8Locale is true when the character type of the locale is UTF-8: the
// first of LC_ALL, LC_CTYPE and LANG that has a value names it.
func utf8Locale() bool {
	for _, k := range []string{"LC_ALL", "LC_CTYPE", "LANG"} {
		if v := os.Getenv(k); v != "" {
			v = strings.ToLower(v)
			return strings.Contains(v, "utf-8") || strings.Contains(v, "utf8")
		}
	}
	return false
}
