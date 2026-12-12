package wfp

import "unsafe"

// Windows SDK fwpmu.h, fwpmtypes.h and fwptypes.h, version 0, x64 only.
// The policy and its exact wire layout are also tested on Linux/amd64.
type guid struct {
	d1     uint32
	d2, d3 uint16
	d4     [8]byte
}

var (
	connect4       = guid{0xc38d57d1, 0x05a7, 0x4c33, [8]byte{0x90, 0x4f, 0x7f, 0xbc, 0xee, 0xe6, 0x0e, 0x82}}
	connect6       = guid{0x4a72393b, 0x319f, 0x44bc, [8]byte{0x84, 0xc3, 0xba, 0x54, 0xdc, 0xb3, 0xb6, 0xb4}}
	appID          = guid{0xd78e1e87, 0x8644, 0x4ea5, [8]byte{0x94, 0x37, 0xd8, 0x09, 0xec, 0xef, 0xc9, 0x71}}
	localInterface = guid{0x4cd62a49, 0x59c3, 0x4969, [8]byte{0xb7, 0xf3, 0xbd, 0xa5, 0xd3, 0x28, 0x90, 0xa4}}
)

const (
	sessionDynamic = 1
	matchEqual     = 0
	fwpUint64      = 4
	fwpByteBlob    = 12
	actionBlock    = 0x1001
	actionPermit   = 0x1002
)

type displayData struct{ name, description *uint16 }

type session0 struct {
	key                      guid
	display                  displayData
	flags, waitMS, processID uint32
	sid                      *byte
	username                 *uint16
	kernelMode               int32
}

func probeSession(name *uint16) session0 {
	return session0{display: displayData{name: name}, flags: sessionDynamic, waitMS: 3000}
}

type byteBlob struct {
	size uint32
	data *byte
}

type subLayer0 struct {
	key          guid
	display      displayData
	flags        uint32
	provider     *guid
	providerData byteBlob
	weight       uint16
}

// Both FWP_UINT64 and FWP_BYTE_BLOB_TYPE store pointers in the union.
type value0 struct {
	kind uint32
	data unsafe.Pointer
}

type condition0 struct {
	field guid
	match uint32
	value value0
}

type action0 struct {
	kind       uint32
	filterType guid
}

type filter0 struct {
	key             guid
	display         displayData
	flags           uint32
	provider        *guid
	providerData    byteBlob
	layer, subLayer guid
	weight          value0
	count           uint32
	conditions      *condition0
	action          action0
	context         [2]uint64
	reserved        *guid
	id              uint64
	effectiveWeight value0
}

func probeFilter(app *byteBlob, luid uint64, layer, subLayer guid, display displayData, permit bool) *filter0 {
	conditions := []condition0{
		{appID, matchEqual, value0{fwpByteBlob, unsafe.Pointer(app)}},
	}
	action, weight := uint32(actionBlock), uint64(1)
	if permit {
		conditions = append(conditions, condition0{localInterface, matchEqual, value0{fwpUint64, unsafe.Pointer(&luid)}})
		action, weight = actionPermit, 2
	}
	return &filter0{
		display: display, layer: layer, subLayer: subLayer,
		weight: value0{fwpUint64, unsafe.Pointer(&weight)},
		count:  uint32(len(conditions)), conditions: &conditions[0],
		action: action0{kind: action},
	}
}
