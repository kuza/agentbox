package manifest

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/kuza/agentbox/internal/sources"
)

// derivedOf gives the value of [values] with this name. Only a text of
// [[sidecars]] and [[warnings]] can use one: a value of [values] cannot use
// another one, and the declared view shows only Settings.
func (r *resolve) derivedOf(path, name string) (substResult, bool) {
	if r.m.f2 == nil || !strings.HasPrefix(path, "sidecars.") && !strings.HasPrefix(path, "warnings.") {
		return substResult{}, false
	}
	if !slices.ContainsFunc(r.m.f2.values, func(d valueDecl) bool { return d.name == name }) {
		return substResult{}, false
	}
	return r.derived[name], true
}

// format2 resolves the parts of format 2, between steps 10 and 11 of "The
// error" (tests/manifest/README). It fills view.Images, view.HostAccess and
// view.plan. After a failed Check it goes on: the menu shows each missing
// Setting.
func (r *resolve) format2(ctx context.Context, view *View) error {
	m := r.m
	p := &Plan{Module: m.name, Owner: m.OwnerKey(), CallerSecret: m.callerSecret}
	view.plan = p
	if m.f2 == nil {
		return nil
	}
	r.pins(view)
	p.Builds = slices.Clone(m.f2.builds)
	p.Networks = slices.Clone(m.f2.networks)
	for _, s := range m.ownSecrets {
		if s != m.spre+m.f2.coreSecret {
			p.Generate = append(p.Generate, s)
		}
	}
	if err := r.values(); err != nil {
		return err
	}
	for i, w := range m.f2.warnings {
		if !r.holds(w.when) {
			continue
		}
		text, _, err := r.text(fmt.Sprintf("warnings.%d.text", i))
		if err != nil {
			return err
		}
		p.Warnings = append(p.Warnings, text)
	}
	for _, d := range m.f2.hostAccess {
		a, ok := r.hostAccess(ctx, d, p)
		if ok && !utf8.ValidString(a.Path+a.Target) {
			// The input of a Hook and the confirmation have the path.
			shown, _ := shownForm(a.Target)
			r.refuse(d, "the path "+shown+" has bytes that are not UTF-8")
			continue
		}
		if ok {
			p.HostAccess = append(p.HostAccess, a)
		}
	}
	view.HostAccess = slices.Clone(p.HostAccess)
	for _, d := range m.f2.sidecars {
		s, err := r.sidecar(d, view)
		if err != nil {
			return err
		}
		p.Sidecars = append(p.Sidecars, s)
	}
	return nil
}

// pins puts the image pins of the Settings into view.Images.
func (r *resolve) pins(view *View) {
	for i, img := range view.Images {
		fk := r.m.f2.pins[img.Name]
		v := r.value[fk]
		if fk == "" || v == "" {
			continue
		}
		why := ""
		if r.m.gitRule {
			// The Consent shows the name of the image: only its version
			// can change.
			name, _, _ := strings.Cut(img.Ref, "@")
			if !pinnedRef(v) || !strings.HasPrefix(v, name+"@") {
				why = "with git rules, an image pin must be " + name + "@sha256:<digest>"
			}
		} else if !imageRefRE.MatchString(v) {
			why = "not the name of an image"
		}
		if why != "" {
			r.setting("image-pin", fk, fmt.Sprintf("%s: %s: %s (image-pin)", r.place[fk], fk, why))
			r.failed[fk] = true
			continue
		}
		view.Images[i].Ref = v
	}
}

// ImagePinOnly is true when the Setting key (a full name) pins an image and
// nothing else in the Manifest uses it.
func (m *Module) ImagePinOnly(key string) bool {
	if m.f2 == nil {
		return false
	}
	name, pin := "", false
	for s, full := range m.full {
		if full == key {
			name = s
		}
	}
	for path, v := range m.v {
		switch {
		case strings.HasPrefix(path, "image_pins."):
			pin = pin || v == name
		case strings.HasPrefix(path, "settings"), path == "image_pins", strings.HasPrefix(path, "images"):
		case v == name || strings.Contains(v, "{"+name+"}") || strings.Contains(v, "{"+name+"."):
			return false
		}
	}
	return pin
}

// holds is true when the condition c is true. A condition on a Setting that
// failed is false: its problem is there already.
func (r *resolve) holds(c *condition) bool {
	switch {
	case c == nil:
		return true
	case r.failed[c.setting]:
		return false
	case c.scheme != "":
		return r.field[c.setting+".scheme"] == c.scheme
	}
	return (r.value[c.setting] != "") == c.set
}

// values computes the values of [values]. A Setting with no value is a
// problem only when a text uses the value.
func (r *resolve) values() error {
	for _, d := range r.m.f2.values {
		var res substResult
		switch {
		case d.url != "" && r.value[d.url] == "" || r.failed[d.url]:
			res.unset = []string{d.url}
		case d.url != "":
			// The input is the path of base: it has no / at its end.
			root := r.field[d.url+".scheme"] + "://" + r.field[d.url+".hostport"]
			path := strings.TrimPrefix(r.field[d.url+".base"], root)
			for _, t := range d.trim {
				for {
					rest, found := strings.CutSuffix(path, t.suffix)
					path = rest
					if !found || !t.repeat {
						break
					}
				}
			}
			res.text = root + path
		case r.failed[d.when.setting]:
			res.unset = []string{d.when.setting}
		default:
			p := "values." + d.name + ".text"
			if !r.holds(d.when) {
				p = "values." + d.name + ".else"
			}
			var err error
			if res, err = r.subst(p, r.m.v[p], "", false); err != nil {
				return err
			}
		}
		r.derived[d.name] = res
	}
	return nil
}

// text expands the text of format 2 at path. A Setting with no value is
// missing, and an empty field is an empty-field, as in the URL of a server.
// ok is false then.
func (r *resolve) text(path string) (text string, ok bool, err error) {
	res, err := r.subst(path, r.m.v[path], "", false)
	if err != nil {
		return "", false, err
	}
	for _, k := range res.unset {
		if !r.failed[k] {
			r.missing(k)
		}
	}
	if len(res.unset) == 0 && res.empty != "" {
		r.emptyField(res.empty, path)
	}
	return res.text, len(res.unset) == 0 && res.empty == "", nil
}

// refuse adds an Access problem of the item d.
func (r *resolve) refuse(d accessDecl, text string) {
	if d.Help != "" {
		text += ": " + messageText(d.Help)
	}
	r.probs = append(r.probs, Problem{Code: "host-file", Key: d.Name, Kind: Access, Effect: TakeAway, Text: text + " (host-file)"})
}

// hostAccess resolves one item of Host access. ok is false when the Module
// does not get the item: a problem, or an optional file with no value.
func (r *resolve) hostAccess(ctx context.Context, d accessDecl, p *Plan) (a HostAccess, ok bool) {
	a = HostAccess{Kind: d.Kind, Name: d.Name, Setting: d.Setting}
	if d.Setting != "" {
		if r.failed[d.Setting] {
			return a, false
		}
		if r.value[d.Setting] == "" {
			if !d.Optional {
				r.missing(d.Setting)
			}
			return a, false
		}
	}
	if d.Kind == AccessProgram {
		return r.hostProgram(ctx, d, a)
	}
	base, text := r.where.Home, d.Path
	if d.Setting != "" {
		text = r.value[d.Setting]
		if !r.deflt[d.Setting] {
			base = r.where.Base
		}
	} else if base == "" && !filepath.IsAbs(text) {
		r.refuse(d, "agentbox does not know its home for the host file "+shownText(text))
		return a, false
	}
	a.Path = text
	if !filepath.IsAbs(text) {
		abs, err := filepath.Abs(filepath.Join(base, text))
		if err != nil {
			r.refuse(d, "agentbox does not know the directory of the host file "+shownText(text))
			return a, false
		}
		a.Path = abs
	}
	shown, _ := shownForm(a.Path)
	if r.host == nil {
		r.refuse(d, "agentbox cannot read the host file "+shown)
		return a, false
	}
	info, err := r.host.Stat(ctx, a.Path)
	if err != nil && d.Setting == "" && d.Optional && isNotExist(err) {
		return a, false
	}
	if err != nil || !info.Mode().IsRegular() || !r.host.Readable(ctx, a.Path) {
		r.refuse(d, "it needs the host file "+shown+", and agentbox cannot read it")
		return a, false
	}
	if a.Target, err = r.host.Resolve(ctx, a.Path); err != nil || !filepath.IsAbs(a.Target) {
		r.refuse(d, "agentbox cannot find the target of the host file "+shown)
		return a, false
	}
	if d.private && info.Mode().Perm()&0o077 != 0 {
		p.Warnings = append(p.Warnings, fmt.Sprintf("%s can hold a secret, and the group or others have a right on it: chmod 600 %s", shown, shellWord(shown)))
	}
	if d.Setting != "" && !r.deflt[d.Setting] && !r.sameFile(ctx, d.Setting, a.Target) {
		a.Confirm = []ConfirmKey{{Owner: r.m.OwnerKey(), Setting: d.Setting, Value: a.Target}}
	}
	return a, true
}

// defaultOf gives the value of the Manifest for the Setting k.
func (r *resolve) defaultOf(k string) string {
	short := k
	if r.m.gitRule {
		short = r.m.short[k]
	}
	v := r.m.v["settings."+short+".default"]
	if r.m.v["settings."+short+".lowercase"] == "1" {
		v = sources.ASCIILower(v)
	}
	return v
}

// sameFile is true when target is the file that the default of the Setting
// k names. Such a value needs no confirmation.
func (r *resolve) sameFile(ctx context.Context, k, target string) bool {
	d := r.defaultOf(k)
	if d == "" || r.where.Home == "" && !filepath.IsAbs(d) {
		return false
	}
	if !filepath.IsAbs(d) {
		d = filepath.Join(r.where.Home, d)
	}
	got, err := r.host.Resolve(ctx, d)
	return err == nil && got == target
}

// hostProgram resolves a host program: the words of the command, with the
// absolute path of the program first, and the port.
func (r *resolve) hostProgram(ctx context.Context, d accessDecl, a HostAccess) (HostAccess, bool) {
	if r.failed[d.Port] {
		return a, false
	}
	if r.value[d.Port] == "" {
		r.missing(d.Port)
		return a, false
	}
	a.Path = r.command[d.Setting]
	var err error
	if a.Target, err = r.host.Resolve(ctx, a.Path); err != nil || !filepath.IsAbs(a.Target) {
		shown, _ := shownForm(a.Path)
		r.refuse(d, "agentbox cannot find the target of the program "+shown)
		return a, false
	}
	a.Args = append(commandWords(r.value[d.Setting])[1:], d.Args...)
	a.Port, _ = strconv.Atoi(r.value[d.Port])
	a.Secret = r.m.spre + r.m.f2.coreSecret
	owner := r.m.OwnerKey()
	if r.value[d.Setting] != r.defaultOf(d.Setting) {
		a.Confirm = append(a.Confirm, ConfirmKey{Owner: owner, Setting: d.Setting, Value: strings.Join(append([]string{a.Target}, a.Args...), " ")})
	}
	if r.value[d.Port] != r.defaultOf(d.Port) {
		a.Confirm = append(a.Confirm, ConfirmKey{Owner: owner, Setting: d.Port, Value: r.value[d.Port]})
	}
	return a, true
}

// sidecar resolves one Sidecar.
func (r *resolve) sidecar(d sidecarDecl, view *View) (Sidecar, error) {
	m := r.m
	s := d.Sidecar
	s.Networks, s.DNS = slices.Clone(s.Networks), slices.Clone(s.DNS)
	s.SecretFiles, s.Parts = slices.Clone(s.SecretFiles), slices.Clone(s.Parts)
	if s.Image.Kind == ImageRegistry {
		for _, img := range view.Images {
			if img.Name == s.Image.Name {
				s.Image.Ref = img.Ref
			}
		}
	}
	for _, name := range d.env {
		text, _, err := r.text(d.path + ".env." + name)
		if err != nil {
			return s, err
		}
		s.Env = append(s.Env, EnvVar{Name: name, Value: text})
	}
	for _, env := range d.secrets {
		at := d.path + ".secret_env." + env
		k := m.v[at]
		list, _ := m.secretEach(k)
		if list == "" {
			s.SecretEnv = append(s.SecretEnv, SecretEnv{Name: env, Secret: m.secret[k]})
			continue
		}
		if r.failed[list] {
			continue
		}
		for i, it := range r.items[list] {
			s.SecretEnv = append(s.SecretEnv, SecretEnv{
				Name:   strings.Replace(env, "{index}", strconv.Itoa(i+1), 1),
				Secret: m.spre + strings.Replace(k, "{item}", it, 1),
			})
		}
	}
	for i := range d.args {
		text, _, err := r.text(fmt.Sprintf("%s.args.%d", d.path, i))
		if err != nil {
			return s, err
		}
		s.Args = append(s.Args, text)
	}
	for _, f := range d.files {
		if !r.holds(f.when) {
			continue
		}
		// An optional host file that is not there has no mount.
		if f.Kind == MountHostFile && !slices.ContainsFunc(view.HostAccess, func(a HostAccess) bool { return a.Name == f.From }) {
			continue
		}
		mount := f.Mount
		if f.template != nil {
			var err error
			if mount.Content, err = r.fill(f); err != nil {
				return s, err
			}
		}
		s.Mounts = append(s.Mounts, mount)
	}
	return s, nil
}

// fill makes the content of a file template: each for_each block one time
// for each item. Only {item} and {index} substitute.
func (r *resolve) fill(f fileDecl) (string, error) {
	if len(f.template) == 1 {
		return f.template[0].text, nil // no block, no copy
	}
	var b strings.Builder
	for _, seg := range f.template {
		if seg.list == "" {
			b.WriteString(seg.text)
			continue
		}
		if r.failed[seg.list] {
			continue
		}
		for i, it := range r.items[seg.list] {
			// The rule of a substituted value (bad-value).
			r.each = seg.list
			if _, err := r.subst(f.at+".template", "{item}", it, true); err != nil {
				return "", err
			}
			b.WriteString(strings.NewReplacer("{item}", it, "{index}", strconv.Itoa(i+1)).Replace(seg.text))
		}
	}
	return b.String(), nil
}
