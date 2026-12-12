package main

/*
#include <stdlib.h>
int protect_socket(int fd);
*/
import "C"

import (
	"context"
	"sync"
	"unsafe"

	"github.com/sagernet/sing-box/experimental/libbox"
)

type session struct {
	box      *libbox.BoxService
	platform *androidPlatform
	bridge   *xhttpBridge
}

// VPN calls arrive on the serial service executor. The socket callback must
// never acquire this lock, since libbox may wait for a dial while closing.
var engine struct {
	sync.Mutex
	candidate, active *session
	directory         string
}

func closeSession(slot **session) {
	if *slot != nil {
		_ = (*slot).box.Close()
		(*slot).bridge.close()
		*slot = nil
	}
}

//export velumSetup
func velumSetup(directory *C.char) C.int {
	engine.Lock()
	defer engine.Unlock()
	path := C.GoString(directory)
	if engine.directory == "" {
		if setupPlatform(path) != nil {
			return 0
		}
		engine.directory = path
	}
	if engine.directory != path {
		return 0
	}
	return 1
}

// Metadata management runs on a separate worker. Never hold the VPN
// executor lock over an HTTPS request or depend on a running VPN session.
//
//export velumGeodata
func velumGeodata(directory, data *C.char, n C.int) *C.char {
	if directory == nil || data == nil || n < 2 || n > 256 {
		return nil
	}
	result, err := manageGeodata(context.Background(), C.GoString(directory), C.GoBytes(unsafe.Pointer(data), n))
	if err != nil {
		return nil
	}
	// The inventory has only ASCII IDs, digests, numbers and booleans.
	return C.CString(string(result))
}

//export velumEndpoint
func velumEndpoint(data *C.char, n C.int) *C.char {
	return C.CString(endpoint(C.GoBytes(unsafe.Pointer(data), n)))
}

//export velumPrepare
func velumPrepare(data *C.char, n C.int, ip, name *C.char, index, mtu C.int) C.int {
	engine.Lock()
	defer engine.Unlock()
	closeSession(&engine.candidate)
	cfg, bridge, err := prepareSession(C.GoBytes(unsafe.Pointer(data), n), C.GoString(ip), engine.directory)
	if err != nil {
		return 0
	}
	p := &androidPlatform{fd: -1, name: C.GoString(name), index: int32(index), mtu: int32(mtu), protect: func(fd int32) bool { return C.protect_socket(C.int(fd)) != 0 }}
	candidate, err := libbox.NewService(cfg, p)
	if err != nil {
		bridge.close()
		return 0
	}
	engine.candidate = &session{candidate, p, bridge}
	return 1
}

//export velumStart
func velumStart(fd C.int) C.int {
	engine.Lock()
	defer engine.Unlock()
	if engine.candidate == nil || fd < 0 {
		return 0
	}
	closeSession(&engine.active)
	next := engine.candidate
	engine.candidate = nil
	next.platform.fd = int32(fd)
	next.bridge.activate(next.platform.protect)
	if err := next.box.Start(); err != nil {
		closeSession(&next)
		return 0
	}
	engine.active = next
	return 1
}

//export velumClose
func velumClose(all C.int) {
	engine.Lock()
	defer engine.Unlock()
	closeSession(&engine.candidate)
	if all != 0 {
		closeSession(&engine.active)
	}
}
