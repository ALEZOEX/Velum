package geodata

import (
	"os"
	"strings"
	"syscall"
)

// ACLs are inherited from the trusted private parent. Reject all reparse
// points, including junctions which need not appear as ordinary symlinks.
func private(info os.FileInfo) bool {
	attr, ok := info.Sys().(*syscall.Win32FileAttributeData)
	return ok && attr.FileAttributes&syscall.FILE_ATTRIBUTE_REPARSE_POINT == 0
}

// Store supplies clean absolute paths. Unlike os.Open, CreateFile needs
// an explicit extended-length prefix on hosts with MAX_PATH enforcement.
func cacheOpenPath(name string) string {
	if len(name) < syscall.MAX_PATH || strings.HasPrefix(name, `\\?\`) || strings.HasPrefix(name, `\\.\`) || strings.HasPrefix(name, `\??\`) {
		return name
	}
	if strings.HasPrefix(name, `\\`) {
		return `\\?\UNC\` + name[2:]
	}
	return `\\?\` + name
}

func openCacheFile(name string) (*os.File, error) {
	// The last component may have changed since Lstat. Inspect the reparse
	// point itself so a substituted symlink cannot redirect the open.
	path, err := syscall.UTF16PtrFromString(cacheOpenPath(name))
	if err != nil {
		return nil, ErrCache
	}
	handle, err := syscall.CreateFile(path, syscall.GENERIC_READ,
		syscall.FILE_SHARE_READ|syscall.FILE_SHARE_WRITE, nil,
		syscall.OPEN_EXISTING, syscall.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return nil, err
	}
	var info syscall.ByHandleFileInformation
	if syscall.GetFileInformationByHandle(handle, &info) != nil ||
		info.NumberOfLinks != 1 || info.FileAttributes&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
		syscall.CloseHandle(handle)
		return nil, ErrCache
	}
	return os.NewFile(uintptr(handle), name), nil
}
