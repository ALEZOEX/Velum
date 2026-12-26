//go:build unix

// Command geoexport copies installed current catalog files for offline transfer.
// From daemon: go run ./internal/geoexport /absolute/cache /absolute/output geoip:ru geosite:youtube
// Both directories must already exist, be private and have trusted parents.
// With --bundle before the paths, publish the combined file last and roll back
// on errors. Otherwise earlier successful exports remain. No network is needed.
package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
	"velum/daemon/geodata"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

// Pin each component without following links, including in parent directories.
func directory(path string) (*os.File, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path || path == "/" {
		return nil, geodata.ErrCache
	}
	dir, err := os.Open("/")
	if err != nil {
		return nil, err
	}
	for _, part := range strings.Split(path[1:], "/") {
		fd, err := unix.Openat(int(dir.Fd()), part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		dir.Close()
		if err != nil {
			return nil, err
		}
		dir = os.NewFile(uintptr(fd), part)
	}
	var st unix.Stat_t
	if unix.Fstat(int(dir.Fd()), &st) != nil || int(st.Uid) != os.Geteuid() || st.Mode&0077 != 0 {
		dir.Close()
		return nil, geodata.ErrCache
	}
	return dir, nil
}

func exportArgs(args []string) ([]string, bool, error) {
	const usage = "usage: geoexport [--bundle] /absolute/cache /absolute/output ID [ID ...] or geoexport --bundle --all /absolute/cache /absolute/output"
	bundle := len(args) > 0 && args[0] == "--bundle"
	if bundle {
		args = args[1:]
		if len(args) > 0 && args[0] == "--all" {
			if len(args) != 3 {
				return nil, false, errors.New(usage)
			}
			args = []string{args[1], args[2]}
			for _, entry := range geodata.Catalog() {
				args = append(args, entry.ID)
			}
		}
		if len(args) > 2+maxBundleItems {
			return nil, false, errors.New("too many catalog IDs for bundle")
		}
	}
	if len(args) < 3 || !filepath.IsAbs(args[0]) || !filepath.IsAbs(args[1]) {
		return nil, false, errors.New(usage)
	}
	seen := make(map[string]bool)
	for _, id := range args[2:] {
		if _, ok := geodata.Lookup(id); !ok || seen[id] {
			return nil, false, errors.New("unknown or duplicate catalog ID")
		}
		seen[id] = true
	}
	return args, bundle, nil
}

func run(args []string) error {
	args, bundle, err := exportArgs(args)
	if err != nil {
		return err
	}
	if os.Geteuid() == 0 || args[1] == args[0] || strings.HasPrefix(args[1], args[0]+"/") {
		return errors.New("run unprivileged with an output directory outside the cache")
	}
	cache, err := directory(args[0])
	if err != nil {
		return err
	}
	defer cache.Close()
	out, err := directory(args[1])
	if err != nil {
		return err
	}
	defer out.Close()
	var files []exportFile
	for _, id := range args[2:] {
		entry, _ := geodata.Lookup(id)
		data, err := read(cache, entry)
		if err != nil {
			return fmt.Errorf("%s: %w", id, err)
		}
		if _, err := geodata.Parse(id, data); err != nil {
			return fmt.Errorf("%s: %w", id, err)
		}
		name := strings.Replace(id, ":", "-", 1) + ".json"
		if bundle {
			files = append(files, exportFile{name, data})
			continue
		}
		if err := write(out, name, data); err != nil {
			return fmt.Errorf("%s: %w", id, err)
		}
		fmt.Println(name, entry.SHA256)
	}
	if bundle {
		return publishBundle(out, files)
	}
	return nil
}

func read(dir *os.File, entry geodata.Entry) ([]byte, error) {
	name := entry.SHA256 + ".json"
	var before unix.Stat_t
	if unix.Fstatat(int(dir.Fd()), name, &before, unix.AT_SYMLINK_NOFOLLOW) != nil || !safe(&before, entry.Size) {
		return nil, geodata.ErrCache
	}
	fd, err := unix.Openat(int(dir.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), name)
	defer f.Close()
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || !safe(&st, entry.Size) || before.Dev != st.Dev || before.Ino != st.Ino {
		return nil, geodata.ErrCache
	}
	return io.ReadAll(io.LimitReader(f, int64(entry.Size)+1))
}

func safe(st *unix.Stat_t, size int) bool {
	return st.Mode&unix.S_IFMT == unix.S_IFREG && int(st.Uid) == os.Geteuid() &&
		st.Mode&0077 == 0 && st.Nlink == 1 && st.Size == int64(size)
}

func write(dir *os.File, name string, data []byte) error {
	fd, err := unix.Openat(int(dir.Fd()), name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	f := os.NewFile(uintptr(fd), name)
	_, err = f.Write(data)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		unix.Unlinkat(int(dir.Fd()), name, 0)
	}
	return err
}
