package oldfiles

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
)

// The removal of the old files: the item "o" of agentbox setup
// (internal/setupmenu). Before ticket 23, these were old_files_list,
// old_files_why, old_files_place and old_files_remove of lib/convert.sh.
// The reminder of a start (old_files_remind) stays in bash.
//
// An old file can go only when all of these are true:
//   - the list marks it as converted (not kept);
//   - its TOML file is there;
//   - the old file is not newer than its TOML file;
//   - AB_CONFIG does not name it;
//   - its path is absolute;
//   - Convert found it in a place of old files (place).
//
// Thus a path that you add to the list by hand stays. A .env file in the
// environment directory is never a place of old files: <repo>.env has the
// passwords of a repository.

// Item is one old file on disk. Why is empty when the file can go, else
// it gives the reason why it stays.
type Item struct {
	Path string
	Why  string
}

// place is true when Convert found old in a place of old files. When the
// environment directory is not known, no .env file is one.
func (st State) place(old string) bool {
	if !st.Found[old] {
		return false
	}
	if !strings.HasSuffix(old, ".env") {
		return true
	}
	if st.EnvDir == "" {
		return false
	}
	dir, err := fullPath(filepath.Dir(old))
	return err == nil && dir != st.EnvDir
}

// why gives the first reason why old cannot go, or "" when it can go
// (old_files_why). abConfig is the value of AB_CONFIG.
func (st State) why(old, abConfig string) string {
	newFile := old
	if i := strings.LastIndex(old, "."); i >= 0 {
		newFile = old[:i]
	}
	newFile += ".toml"
	mark, listed := st.Listed[old]
	switch {
	case mark == Kept:
		return "kept: your TOML file was there before the conversion"
	case !listed:
		return "did not convert: read the warning of the start"
	case !isFile(newFile):
		return "no TOML file: " + newFile + " is missing"
	case newer(old, newFile):
		return "changed after the conversion: move the change to " + newFile
	case old == abConfig:
		return "AB_CONFIG names it: change AB_CONFIG to the .toml file first"
	case !strings.HasPrefix(old, "/"):
		return "relative path: remove it yourself"
	case !st.place(old) && st.Partial:
		return "the settings file cannot be read"
	case !st.place(old):
		return "not a place of old files: remove it yourself"
	}
	return ""
}

// List gives the old files on disk: the paths of the list in their order,
// then the old files that did not convert, in the order of their bytes.
// It reads the list again into st. home is the directory of your files,
// and abConfig the value of AB_CONFIG.
func List(st *State, home, abConfig string) []Item {
	st.Listed, _ = ReadList(ListFile(home))
	var paths []string
	if data, err := os.ReadFile(ListFile(home)); err == nil {
		lines := strings.Split(string(data), "\n")
		for _, line := range lines[:len(lines)-1] {
			paths = append(paths, strings.TrimPrefix(line, "kept "))
		}
	}
	var notListed []string
	for old := range st.Found {
		if _, ok := st.Listed[old]; !ok {
			notListed = append(notListed, old)
		}
	}
	sort.Strings(notListed)
	paths = append(paths, notListed...)
	var items []Item
	seen := map[string]bool{}
	for _, old := range paths {
		if old == "" || seen[old] || !isFile(old) {
			continue
		}
		seen[old] = true
		items = append(items, Item{Path: old, Why: st.why(old, abConfig)})
	}
	return items
}

// Remove removes each old file of paths that can go now, and its line in
// the list (old_files_remove). Under the lock, it reads the list and the
// files again: a start at the same time can change them. It also removes
// the line of each file that is not on disk. It keeps a relative line, and
// the line of a file that it cannot remove. It writes "removed <path>" or
// "kept <path>: <reason>" for each old file on disk. The result: 0 when it
// removed each of them, 1 when one stays, and 2 when it cannot take the
// lock or write the list.
func Remove(st *State, home, abConfig string, paths []string, stdout, stderr io.Writer) int {
	list := ListFile(home)
	nothing := func() int {
		fmt.Fprintf(stderr, "error: cannot change %s: nothing removed\n", list)
		return 2
	}
	if os.MkdirAll(home, 0o777) != nil {
		return nothing()
	}
	lock, err := os.OpenFile(filepath.Join(home, "convert.lock"), os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o666)
	if err != nil {
		return nothing()
	}
	defer lock.Close()
	if flock(lock) != nil {
		return nothing()
	}
	st.Listed, _ = ReadList(list)
	rc, removed := 0, false
	for _, old := range paths {
		if !isFile(old) {
			continue
		}
		why := st.why(old, abConfig)
		if why == "" && os.Remove(old) != nil {
			why = "cannot remove it"
		}
		if why == "" {
			fmt.Fprintf(stdout, "removed %s\n", old)
			removed = true
		} else {
			fmt.Fprintf(stdout, "kept %s: %s\n", old, why)
			rc = 1
		}
	}
	if isFile(list) {
		if data, err := os.ReadFile(list); err == nil {
			lines := strings.Split(string(data), "\n")
			lines = lines[:len(lines)-1]
			keep := slices.DeleteFunc(slices.Clone(lines), func(line string) bool {
				old := strings.TrimPrefix(line, "kept ")
				return line == "" || (strings.HasPrefix(old, "/") && !isFile(old))
			})
			if len(keep) != len(lines) && !writeList(list, keep) {
				if removed {
					fmt.Fprintf(stderr, "error: removed the files, but cannot write %s; the next removal cleans it\n", list)
				} else {
					fmt.Fprintf(stderr, "error: cannot change %s: nothing removed\n", list)
				}
				rc = 2
			}
		}
	}
	st.Listed, _ = ReadList(list)
	return rc
}

// writeList writes the lines into the list through <list>.new and a
// rename. A fixed name is safe under the lock.
func writeList(list string, lines []string) bool {
	text := ""
	for _, l := range lines {
		text += l + "\n"
	}
	if os.WriteFile(list+".new", []byte(text), 0o666) != nil || os.Rename(list+".new", list) != nil {
		os.Remove(list + ".new")
		return false
	}
	return true
}
