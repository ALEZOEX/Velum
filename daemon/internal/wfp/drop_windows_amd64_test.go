//go:build wfp_lab

package wfp

import (
	"errors"
	"fmt"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

func eventStamp() uint64 {
	var ts windows.Filetime
	windows.GetSystemTimeAsFileTime(&ts)
	return uint64(ts.HighDateTime)<<32 | uint64(ts.LowDateTime)
}

// Sample only the short interval of this send. No audit or engine options
// are changed, and unrelated events are neither logged nor retained.
func readDrop(s *nativePolicy, key dropKey) (matched bool, err error) {
	dll := windows.NewLazySystemDLL("fwpuclnt.dll")
	create := dll.NewProc("FwpmNetEventCreateEnumHandle0")
	list := dll.NewProc("FwpmNetEventEnum0")
	destroy := dll.NewProc("FwpmNetEventDestroyEnumHandle0")
	for _, fn := range []*windows.LazyProc{create, list, destroy} {
		if err := fn.Find(); err != nil {
			return false, err
		}
	}
	template := struct {
		start, end uint64
		count      uint32
		conditions *condition0
	}{start: key.since, end: eventStamp()}
	var enum uintptr
	rc, _, _ := create.Call(s.handle, uintptr(unsafe.Pointer(&template)), uintptr(unsafe.Pointer(&enum)))
	if err = status(create, rc); err != nil {
		return false, err
	}
	defer func() {
		rc, _, _ := destroy.Call(s.handle, enum)
		err = errors.Join(err, status(destroy, rc))
	}()
	const capacity = 64
	for page := 0; page < 16; page++ {
		var entries **netEvent0
		var n uint32
		rc, _, _ := list.Call(s.handle, enum, capacity, uintptr(unsafe.Pointer(&entries)), uintptr(unsafe.Pointer(&n)))
		if err = status(list, rc); err != nil {
			return false, err
		}
		if entries == nil {
			if n != 0 {
				return false, errors.New("empty WFP event page")
			}
			return false, nil
		}
		if n <= capacity {
			for _, event := range unsafe.Slice(entries, n) {
				if key.matches(event) {
					matched = true
					break
				}
			}
		}
		s.free.Call(uintptr(unsafe.Pointer(&entries)))
		if n > capacity {
			return false, errors.New("oversized WFP event page")
		}
		if matched || n < capacity {
			return matched, nil
		}
	}
	return false, errors.New("WFP event query limit exceeded")
}

func requireDrop(s *nativePolicy, key dropKey) error {
	deadline := time.Now().Add(2500 * time.Millisecond)
	for {
		matched, err := readDrop(s, key)
		if err != nil {
			return err
		}
		if matched {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("no matching BFE classify drop for protocol %d, %s ports %d -> %d (filter %d)", key.protocol, key.addr, key.src, key.dst, key.filterID)
		}
		time.Sleep(100 * time.Millisecond)
	}
}
