//go:build unix

package geodata

import (
	"os"
	"syscall"
)

func private(info os.FileInfo) bool {
	st, ok := info.Sys().(*syscall.Stat_t)
	return ok && int(st.Uid) == os.Geteuid() && info.Mode().Perm()&0077 == 0 && (info.IsDir() || st.Nlink == 1)
}

func openCacheFile(name string) (*os.File, error) {
	// Do not block on a FIFO or follow a symlink swapped in after Lstat.
	return os.OpenFile(name, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
}
