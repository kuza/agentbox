package release

import (
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
)

// Place copies the release tree into <install dir>/versions/<version>, and
// makes the copy read-only, as release_place of lib/release.sh: no file or
// directory in it has a write bit, and the directory .git does not go.
// The copy goes to <version>.tmp first, thus an interrupted copy leaves
// no half version. A version of the same name, and a <version>.tmp of an
// interrupted copy, go first.
func (e *Env) Place(tree, version string) error {
	versions := filepath.Join(e.InstallDir, "versions")
	dst := filepath.Join(versions, version)
	tmp := dst + ".tmp"
	if err := os.MkdirAll(versions, 0o777); err != nil {
		return err
	}
	for _, old := range []string{dst, tmp} {
		if err := removeTree(old); err != nil {
			return err
		}
	}
	if err := copyTree(tree, tmp); err != nil {
		return err
	}
	if err := removeTree(filepath.Join(tmp, ".git")); err != nil {
		return err
	}
	if err := chmodTree(tmp, 0, 0o222); err != nil {
		return err
	}
	if err := chmodBits(tmp, 0o200, 0); err != nil {
		return err
	}
	if err := os.Rename(tmp, dst); err != nil {
		return err
	}
	return chmodBits(dst, 0, 0o200)
}

// removeTree removes path and all in it, also when it is read-only. A
// missing path is no error. A link is removed, not followed. It refuses the
// paths of CheckRemovable.
func removeTree(path string) error {
	if err := CheckRemovable(path); err != nil {
		return err
	}
	if _, err := os.Lstat(path); errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err := chmodTree(path, 0o200, 0); err != nil {
		return err
	}
	return os.RemoveAll(path)
}

// chmodTree adds the mode bits set and removes the bits clear on root and
// on each file and directory in it, as "chmod -R". It does not follow
// links and does not change them.
func chmodTree(root string, set, clear fs.FileMode) error {
	// Set the bits of a directory before the walk reads it: a directory
	// with no read bit for the owner cannot be read.
	return filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.Type()&fs.ModeSymlink != 0 {
			return nil
		}
		return chmodBits(path, set, clear)
	})
}

// chmodBits adds the bits set and removes the bits clear of the
// permissions of one path.
func chmodBits(path string, set, clear fs.FileMode) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	perm := info.Mode() & (fs.ModePerm | fs.ModeSetuid | fs.ModeSetgid | fs.ModeSticky)
	if mode := (perm | set) &^ clear; mode != perm {
		return os.Chmod(path, mode)
	}
	return nil
}

// copyTree copies the directory src to the new path dst, as "cp -R": the
// directories, the regular files and the links (as links). A new file or
// directory gets the permission bits of its source, less the umask.
func copyTree(src, dst string) error {
	type dirMode struct {
		path string
		perm fs.FileMode
	}
	var dirs []dirMode
	err := filepath.WalkDir(src, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		to := filepath.Join(dst, rel)
		info, err := d.Info()
		if err != nil {
			return err
		}
		switch {
		case d.IsDir():
			// Write access for the copy of the content first; the mode
			// of the source after the walk.
			dirs = append(dirs, dirMode{to, info.Mode().Perm()})
			return os.Mkdir(to, 0o700)
		case d.Type()&fs.ModeSymlink != 0:
			target, err := os.Readlink(path)
			if err != nil {
				return err
			}
			return os.Symlink(target, to)
		case d.Type().IsRegular():
			return copyFile(path, to, info.Mode().Perm())
		}
		return &fs.PathError{Op: "copy", Path: path, Err: errors.New("not a regular file, directory or link")}
	})
	if err != nil {
		return err
	}
	mask := umask()
	for _, d := range dirs {
		if err := os.Chmod(d.path, d.perm&^mask); err != nil {
			return err
		}
	}
	return nil
}

// umask gives the file mode creation mask of the process.
func umask() fs.FileMode {
	m := syscall.Umask(0)
	syscall.Umask(m)
	return fs.FileMode(m)
}

func copyFile(src, dst string, perm fs.FileMode) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, perm)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}
