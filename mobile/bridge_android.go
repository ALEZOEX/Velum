package main

/*
#include <stdlib.h>
int protect_socket(int fd);
*/
import "C"

import (
	"github.com/sagernet/sing-box/experimental/libbox"
	"sync"
	"unsafe"
)

type session struct {
	box      *libbox.BoxService
	platform *androidPlatform
}

// JNI calls arrive on the serial service executor. The socket callback must
// never acquire this lock, since libbox may wait for a dial while closing.
var engine struct {
	sync.Mutex
	candidate, active *session
}

func closeSession(slot **session) {
	if *slot != nil {
		_ = (*slot).box.Close()
		*slot = nil
	}
}

//export velumEndpoint
func velumEndpoint(data *C.char, n C.int) *C.char {
	return C.CString(endpoint(C.GoBytes(unsafe.Pointer(data), n)))
}

//export velumPrepare
func velumPrepare(data *C.char, n C.int, ip *C.char) C.int {
	engine.Lock()
	defer engine.Unlock()
	closeSession(&engine.candidate)
	cfg, err := prepare(C.GoBytes(unsafe.Pointer(data), n), C.GoString(ip))
	if err != nil {
		return 0
	}
	p := &androidPlatform{fd: -1, protect: func(fd int32) bool { return C.protect_socket(C.int(fd)) != 0 }}
	candidate, err := libbox.NewService(cfg, p)
	if err != nil {
		return 0
	}
	engine.candidate = &session{candidate, p}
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
	if err := next.box.Start(); err != nil {
		_ = next.box.Close()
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
