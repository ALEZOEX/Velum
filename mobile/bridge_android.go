package main

/*
#include <stdlib.h>
int protect_socket(int fd);
int bind_probe(long long id, int fd);
*/
import "C"

import (
	"context"
	"sync"
	"unsafe"

	"velum/daemon/geodata"
	"velum/daemon/wireguardprofile"
)

// VPN calls arrive on the serial service executor. The socket callback must
// never acquire this lock, since libbox may wait for a dial while closing.
var engine struct {
	sync.Mutex
	sessions
	directory string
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
	return C.CString(geodataResponse(manageGeodata(
		context.Background(), C.GoString(directory), C.GoBytes(unsafe.Pointer(data), n),
	)))
}

//export velumImportGeodata
func velumImportGeodata(directory, data *C.char, n C.int) *C.char {
	if directory == nil || data == nil || n < 2 || n > geodata.MaxImportRequest {
		return nil
	}
	// The JNI wrapper owns this copy until the synchronous import returns.
	body := unsafe.Slice((*byte)(unsafe.Pointer(data)), int(n))
	return C.CString(geodataResponse(importGeodata(context.Background(), C.GoString(directory), body)))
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
	candidate, err := newProxySession(cfg, p, bridge)
	if err != nil {
		bridge.close()
		return 0
	}
	engine.candidate = candidate
	return 1
}

var checks probeJobs

//export velumStopCheck
func velumStopCheck(id C.longlong) {
	checks.stop(int64(id))
}

//export velumCheckActive
func velumCheckActive(id C.longlong) C.int {
	return C.int(checks.run(int64(id), func(ctx context.Context) int {
		engine.Lock()
		s := engine.active
		engine.Unlock()
		result := s.checkProxy(ctx)
		engine.Lock()
		defer engine.Unlock()
		if engine.active != s {
			return 0
		}
		return result
	}))
}

// Only the serial VPN worker may call this entry. No probe owns the TUN
// or changes the global socket route for an established tunnel.
//
//export velumCheckCandidate
func velumCheckCandidate(id C.longlong, data *C.char, n C.int, ip, name *C.char, index, mtu C.int) C.int {
	if data == nil || n <= 0 || n > 1<<20 || ip == nil || name == nil || index <= 0 {
		return 0
	}
	return C.int(checks.run(int64(id), func(ctx context.Context) int {
		engine.Lock()
		idle, directory := engine.active == nil && engine.candidate == nil, engine.directory
		engine.Unlock()
		if !idle || directory == "" {
			return 0
		}
		p := &androidPlatform{fd: -1, name: C.GoString(name), index: int32(index), mtu: int32(mtu),
			protect: func(fd int32) bool {
				return ctx.Err() == nil && C.bind_probe(id, C.int(fd)) != 0 && ctx.Err() == nil
			}}
		defer p.closed.Store(true)
		return checkCandidateProxy(ctx, unsafe.Slice((*byte)(unsafe.Pointer(data)), int(n)), C.GoString(ip), directory, p)
	}))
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

// Retire the old socket callbacks before Kotlin publishes a new route.
// The prepared candidate still owns its resources until start or close.
//
//export velumCloseActive
func velumCloseActive() {
	engine.Lock()
	defer engine.Unlock()
	closeSession(&engine.active)
}

//export velumStart
func velumStart(fd C.int) C.int {
	engine.Lock()
	defer engine.Unlock()
	if engine.start(int32(fd)) {
		return 1
	}
	return 0
}

//export velumClose
func velumClose(all C.int) {
	engine.Lock()
	defer engine.Unlock()
	engine.close(all != 0)
}
