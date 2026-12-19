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

	"github.com/sagernet/sing-box/experimental/clashapi/trafficontrol"
	"github.com/sagernet/sing-box/experimental/libbox"
	"velum/daemon/wireguardprofile"
)

type session struct {
	box      *libbox.BoxService
	platform *androidPlatform
	bridge   *xhttpBridge
	routes   *trafficontrol.Manager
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

//export velumWireGuardEndpoint
func velumWireGuardEndpoint(data *C.char, n C.int) *C.char {
	if data == nil || n <= 0 || n > wireguardprofile.MaxBytes {
		return C.CString("")
	}
	// Borrow the Java bytes only for this call. The parser retains no input.
	config := unsafe.Slice((*byte)(unsafe.Pointer(data)), int(n))
	return C.CString(wireGuardEndpoint(config))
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
	candidate, routes, err := newMobileService(cfg, p)
	if err != nil {
		bridge.close()
		return 0
	}
	engine.candidate = &session{candidate, p, bridge, routes}
	return 1
}

//export velumRoutes
func velumRoutes() *C.char {
	engine.Lock()
	defer engine.Unlock()
	if engine.active == nil {
		return nil
	}
	data := mobileRoutes(engine.active.routes)
	if data == nil {
		return nil
	}
	return C.CString(string(data))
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
