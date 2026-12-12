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
