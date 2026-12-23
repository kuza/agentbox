// Package index writes module.index: a snapshot of the declared part of a
// Module. agentbox uninstall reads it to find the images and the Secrets
// of a Module that is gone, or of a Module with a Manifest that agentbox
// cannot read. The format is a data contract (lib/mcp.sh, the comment
// before mcp_index_save).
//
// Format 1: pairs of fields. Each field ends with a NUL byte
// ("<key>\0<value>\0"). The keys come in this order:
//
//	index.format      1
//	manifest.sha      the sha256 of module.toml, in hex
//	images            the images, with a space between them
//	secrets           the Podman names of the Secrets with no for_each
//	own_secrets       the Podman names of the own Secrets
//	caller_secret     the Podman name of the Caller token, or empty
//	secrets.for_each  the Podman names that agentbox made through for_each,
//	                  sorted, each one time. agentbox adds names. Only
//	                  uninstall removes them.
//
// A list is empty when the Module has none. A reader ignores a key that
// it does not know. A file that agentbox setup made before the first
// start has index.format and secrets.for_each only.
package index

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"syscall"

	"github.com/kuza/agentbox/internal/manifest"
)

// Encode gives the bytes of module.index of m, with the for_each names
// forEach. The names are sorted, each one time (Names).
func Encode(m *manifest.Module, forEach []string) []byte {
	d := m.Declared()
	images := make([]string, 0, len(d.Images))
	for _, img := range d.Images {
		images = append(images, img.Ref)
	}
	return encode([]string{
		"index.format", "1",
		"manifest.sha", m.ManifestSHA(),
		"images", strings.Join(images, " "),
		"secrets", strings.Join(m.Secrets(), " "),
		"own_secrets", strings.Join(d.OwnSecrets, " "),
		"caller_secret", d.CallerSecret,
		"secrets.for_each", Names(forEach),
	})
}

func encode(fields []string) []byte {
	var b bytes.Buffer
	for _, f := range fields {
		b.WriteString(f)
		b.WriteByte(0)
	}
	return b.Bytes()
}

// Names gives the names sorted by bytes, each one time, with a space
// between them. An empty name goes away.
func Names(names []string) string {
	var out []string
	for _, n := range names {
		if n != "" {
			out = append(out, n)
		}
	}
	sort.Strings(out)
	return strings.Join(slices.Compact(out), " ")
}

// List gives the names of a list value of an index field. A space, a tab
// and a new line separate names: agentbox writes one line, but a file
// from outside agentbox can have more.
func List(value string) []string {
	return strings.FieldsFunc(value, func(r rune) bool { return r == ' ' || r == '\t' || r == '\n' })
}

// Read gives the fields of an index file, as pairs. It is damaged when the
// last field has no NUL at its end, when the last key has no value, or when
// a key is empty. A damaged file gives the pairs that it has: a last field
// with no NUL stays, and a last key with no value goes.
func Read(data []byte) (fields []string, damaged bool) {
	if len(data) > 0 {
		parts := strings.Split(string(data), "\x00")
		last := parts[len(parts)-1]
		fields = parts[:len(parts)-1]
		if last != "" {
			fields = append(fields, last)
			damaged = true
		}
	}
	if len(fields)%2 != 0 {
		fields = fields[:len(fields)-1]
		damaged = true
	}
	for i := 0; i < len(fields); i += 2 {
		if fields[i] == "" {
			damaged = true
		}
	}
	return fields, damaged
}

// Values gives the names in the list values of the fields with the keys,
// in the order of the fields. A key that is there two times gives the
// names of both.
func Values(fields []string, keys ...string) []string {
	var out []string
	for i := 0; i+1 < len(fields); i += 2 {
		if slices.Contains(keys, fields[i]) {
			out = append(out, List(fields[i+1])...)
		}
	}
	return out
}

// SecretKeys are the fields with the Podman names of the Secrets.
var SecretKeys = []string{"secrets", "own_secrets", "caller_secret", "secrets.for_each"}

// value gives the value of key in fields. The last pair with the key wins.
func value(fields []string, key string) (string, bool) {
	v, ok := "", false
	for i := 0; i+1 < len(fields); i += 2 {
		if fields[i] == key {
			v, ok = fields[i+1], true
		}
	}
	return v, ok
}

// ErrNoHash is the error of Save for a Module with a Load problem: it has
// no hash of module.toml.
var ErrNoHash = errors.New("no hash for the index")

// Save writes the cache index file of m when it changed. A file that is
// current stays as it is. The new file keeps the for_each names of the
// earlier file. lock is the lock file of the cache directory: it stops two
// starts at the same time from losing names. An error means that Save
// cannot write the file. The caller warns and goes on, because only
// uninstall needs the index.
func Save(file, lock string, m *manifest.Module) error {
	if len(m.Problems()) > 0 || m.ManifestSHA() == "" {
		return ErrNoHash
	}
	if data, err := readFile(file); err == nil {
		if fields, damaged := Read(data); !damaged {
			fe, _ := value(fields, "secrets.for_each")
			if bytes.Equal(data, Encode(m, List(fe))) {
				return nil
			}
		}
	}
	return write(file, lock, func(fields []string) []byte {
		fe, _ := value(fields, "secrets.for_each")
		return Encode(m, List(fe))
	})
}

// Add adds the for_each names to the cache index file. It copies each
// other pair of the earlier file, also a pair that this version does not
// know. A file that has index.format and each name stays as it is.
func Add(file, lock string, names []string) error {
	if data, err := readFile(file); err == nil {
		fields, damaged := Read(data)
		_, format := value(fields, "index.format")
		fe, _ := value(fields, "secrets.for_each")
		have := List(fe)
		current := !damaged && format
		for _, n := range names {
			if n != "" && !slices.Contains(have, n) {
				current = false
			}
		}
		if current {
			return nil
		}
	}
	return write(file, lock, func(fields []string) []byte {
		var order []string
		old := map[string]string{}
		for i := 0; i+1 < len(fields); i += 2 {
			k := fields[i]
			if k == "" {
				continue
			}
			if _, ok := old[k]; !ok {
				order = append(order, k)
			}
			old[k] = fields[i+1]
		}
		if _, ok := old["index.format"]; !ok {
			order = append([]string{"index.format"}, order...)
		}
		if _, ok := old["secrets.for_each"]; !ok {
			order = append(order, "secrets.for_each")
		}
		if old["index.format"] == "" {
			old["index.format"] = "1"
		}
		old["secrets.for_each"] = Names(append(List(old["secrets.for_each"]), names...))
		var out []string
		for _, k := range order {
			out = append(out, k, old[k])
		}
		return encode(out)
	})
}

// readFile reads file when it is a regular file, after links (the test -f
// of bash).
func readFile(file string) ([]byte, error) {
	info, err := os.Stat(file)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errors.New("not a file")
	}
	return os.ReadFile(file)
}

// write makes the new content of file under the lock, from the fields of
// the earlier file, and renames a new file over file.
func write(file, lock string, content func(fields []string) []byte) error {
	if err := os.MkdirAll(filepath.Dir(file), 0o777); err != nil {
		return err
	}
	l, err := os.OpenFile(lock, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
	if err != nil {
		return err
	}
	defer l.Close()
	if err := syscall.Flock(int(l.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	var fields []string
	if info, err := os.Stat(file); err == nil && info.Mode().IsRegular() {
		data, err := os.ReadFile(file)
		if err != nil {
			return err
		}
		fields, _ = Read(data)
	}
	tmp, err := os.CreateTemp(filepath.Dir(file), filepath.Base(file)+".*")
	if err != nil {
		return err
	}
	_, err = tmp.Write(content(fields))
	if cerr := tmp.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Rename(tmp.Name(), file)
	}
	if err != nil {
		os.Remove(tmp.Name())
	}
	return err
}
