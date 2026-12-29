//go:build linux && !android

package processowner

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

// Resolve scans visible processes for (0,0), or validates a single PID/FD hint.
// Neither mode retains information between requests.
func Resolve(inode, pid, fd uint32) (Process, error) {
	uid := os.Getuid()
	if uid == 0 || uid != os.Geteuid() || inode == 0 || pid == 0 && fd != 0 {
		return Process{}, errUnknown
	}
	return resolve("/proc", uint32(uid), "socket:["+decimal(inode)+"]", pid, fd)
}

func decimal(n uint32) string {
	return strconv.FormatUint(uint64(n), 10)
}

func owned(dir string, uid uint32) bool {
	info, err := os.Lstat(dir)
	return err == nil && info.IsDir() && info.Sys().(*syscall.Stat_t).Uid == uid
}

func matches(link, target string) bool {
	value, err := os.Readlink(link)
	return err == nil && value == target
}

// Only follow the kernel's exe magic link. The user's path can be
// inaccessible here (ProtectHome, PrivateTmp, another mount namespace).
// Opening the spelling supplied by readlink would also let an application
// steer the helper into an arbitrary file or a blocking mount.
func verify(dir string, uid uint32, target string, pid, fd uint32) (Process, error) {
	link := dir + "/fd/" + decimal(fd)
	exe := dir + "/exe"
	if !owned(dir, uid) || !matches(link, target) {
		return Process{}, errUnknown
	}
	path, err := os.Readlink(exe)
	if err != nil || !filepath.IsAbs(path) || strings.HasSuffix(path, " (deleted)") {
		return Process{}, errUnknown
	}
	file, err := os.Stat(exe)
	if err != nil || !file.Mode().IsRegular() {
		return Process{}, errUnknown
	}
	running, err := os.Stat(exe)
	if err != nil || !os.SameFile(file, running) || !matches(link, target) || !matches(exe, path) || !owned(dir, uid) {
		return Process{}, errUnknown
	}
	return Process{PID: pid, FD: fd, Path: path}, nil
}

// Bound work even if descriptors are being created during enumeration.
func walk(dir string, budget *int, visit func(uint32) error) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	for {
		names, err := f.Readdirnames(128)
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		*budget -= len(names)
		if *budget < 0 {
			return errUnknown
		}
		for _, name := range names {
			n, err := strconv.ParseUint(name, 10, 32)
			if err == nil {
				if err := visit(uint32(n)); err != nil {
					return err
				}
			}
		}
	}
}

func resolve(root string, uid uint32, target string, pid, fd uint32) (Process, error) {
	if pid != 0 {
		return verify(root+"/"+decimal(pid), uid, target, pid, fd)
	}
	budget := 1 << 17
	var owner Process
	err := walk(root, &budget, func(pid uint32) error {
		dir := root + "/" + decimal(pid)
		if pid == 0 || !owned(dir, uid) {
			return nil
		}
		err := walk(dir+"/fd", &budget, func(fd uint32) error {
			value, err := os.Readlink(dir + "/fd/" + decimal(fd))
			if errors.Is(err, os.ErrNotExist) || errors.Is(err, os.ErrPermission) {
				return nil
			}
			if err != nil {
				return err
			}
			if value != target {
				return nil
			}
			candidate, err := verify(dir, uid, target, pid, fd)
			if err != nil || owner.PID != 0 && owner.Path != candidate.Path {
				return errUnknown
			}
			owner = candidate
			return nil
		})
		if errors.Is(err, os.ErrPermission) || errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	})
	if err != nil || owner.PID == 0 {
		return Process{}, errUnknown
	}
	current, err := verify(root+"/"+decimal(owner.PID), uid, target, owner.PID, owner.FD)
	if err != nil || current != owner {
		return Process{}, errUnknown
	}
	return current, nil
}
