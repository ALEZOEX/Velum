package geodata

import (
	"os"
	"syscall"
)

// ACLs are inherited from the trusted private parent. Reject all reparse
// points, including junctions which need not appear as ordinary symlinks.
func private(info os.FileInfo) bool {
	attr, ok := info.Sys().(*syscall.Win32FileAttributeData)
	return ok && attr.FileAttributes&syscall.FILE_ATTRIBUTE_REPARSE_POINT == 0
}

func openCacheFile(name string) (*os.File, error) {
	// The last component may have changed since Lstat. Inspect the reparse
	// point itself so a substituted symlink cannot redirect the open.
	path, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return nil, ErrCache
	}
	handle, err := syscall.CreateFile(path, syscall.GENERIC_READ,
		syscall.FILE_SHARE_READ|syscall.FILE_SHARE_WRITE, nil,
		syscall.OPEN_EXISTING, syscall.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(handle), name)
	var info syscall.ByHandleFileInformation
	if syscall.GetFileInformationByHandle(syscall.Handle(file.Fd()), &info) != nil ||
		info.NumberOfLinks != 1 || info.FileAttributes&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
		file.Close()
		return nil, ErrCache
	}
	return file, nil
}
