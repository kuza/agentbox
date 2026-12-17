package manifest

import (
	"crypto/sha1"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"sort"
	"unicode/utf8"
)

// badEntry is an entry of the directory of the Module that Load cannot
// put into the tree id. Load makes a Broken problem from it.
type badEntry struct {
	path string // the path in the directory of the Module
	code string // not-a-file, unreadable or bad-file-name
	text string
}

func (e *badEntry) Error() string { return e.path + ": " + e.text }

// tree computes the git tree id of a directory, as mcp_git_dir_tree
// (lib/mcp-git.sh) makes it with git hash-object --no-filters and git
// mktree. It keeps the bytes of module.toml at the top.
//
//   - A file is a blob. Its mode is 100755 when its owner can run it, else
//     100644.
//   - A directory is a tree, also an empty one.
//   - The entries have the sort order of git: a directory sorts as its
//     name with a "/" at its end.
//
// A link or another special file, an entry that agentbox cannot read, and
// a name that is not UTF-8 give a *badEntry. Each other error is a fault
// of the fsys.
type tree struct {
	fsys     fs.FS
	manifest []byte // the bytes of module.toml
}

func (t *tree) id(dir string) (string, error) {
	entries, err := fs.ReadDir(t.fsys, dir)
	if errors.Is(err, fs.ErrPermission) {
		return "", &badEntry{path: dir, code: "unreadable", text: "agentbox cannot read this directory"}
	} else if err != nil {
		return "", err
	}
	type entry struct {
		mode, name, key string
		id              []byte
	}
	list := make([]entry, 0, len(entries))
	for _, e := range entries {
		p := path.Join(dir, e.Name())
		if !utf8.ValidString(e.Name()) {
			// io/fs cannot open such a name. Thus there is no tree id.
			return "", &badEntry{path: p, code: "bad-file-name", text: "the name is not UTF-8: rename the file"}
		}
		switch {
		case e.Type().IsDir():
			id, err := t.id(p)
			if err != nil {
				return "", err
			}
			raw, _ := hex.DecodeString(id)
			list = append(list, entry{mode: "40000", name: e.Name(), key: e.Name() + "/", id: raw})
		case e.Type().IsRegular():
			// A directory with the r bit and no x bit gives its names,
			// but not the facts of its files: lstat fails.
			info, err := e.Info()
			if errors.Is(err, fs.ErrPermission) {
				return "", &badEntry{path: p, code: "unreadable", text: "agentbox cannot read this file"}
			} else if err != nil {
				return "", err
			}
			data, err := fs.ReadFile(t.fsys, p)
			if errors.Is(err, fs.ErrPermission) {
				return "", &badEntry{path: p, code: "unreadable", text: "agentbox cannot read this file"}
			} else if err != nil {
				return "", err
			}
			if p == "module.toml" {
				t.manifest = data
			}
			mode := "100644"
			if info.Mode().Perm()&0o100 != 0 {
				mode = "100755"
			}
			list = append(list, entry{mode: mode, name: e.Name(), key: e.Name(), id: object("blob", data)})
		default:
			return "", &badEntry{path: p, code: "not-a-file",
				text: "not a file or a directory: a Module can have only files and directories; replace a link or a special file with a regular file"}
		}
	}
	sort.Slice(list, func(i, j int) bool { return list[i].key < list[j].key })
	var body []byte
	for _, e := range list {
		body = append(body, e.mode+" "+e.name+"\x00"...)
		body = append(body, e.id...)
	}
	return hex.EncodeToString(object("tree", body)), nil
}

// object gives the SHA-1 id of a git object of the type typ.
func object(typ string, data []byte) []byte {
	h := sha1.New()
	fmt.Fprintf(h, "%s %d\x00", typ, len(data))
	h.Write(data)
	return h.Sum(nil)
}
