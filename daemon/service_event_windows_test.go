//go:build windows

package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"testing"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// These tests never open a registry handle. The hosted SCM test covers the
// actual service and Application keys in a disposable Windows VM.
type testEventValue struct {
	kind uint32
	data []byte
}

type testEventKey struct {
	values              map[string]testEventValue
	info                eventSourceMetadata
	failWrite, failRead string
	changing            bool
}

func newTestEventKey() *testEventKey {
	return &testEventKey{values: map[string]testEventValue{}, info: eventSourceMetadata{modified: 17, descriptor: "original"}}
}

func (k *testEventKey) metadata() (eventSourceMetadata, error) {
	k.info.values = uint32(len(k.values))
	if k.changing {
		k.info.modified++
	}
	return k.info, nil
}

func (k *testEventKey) GetValue(name string, buf []byte) (int, uint32, error) {
	if k.failRead == name {
		return 0, 0, windows.ERROR_ACCESS_DENIED
	}
	v, ok := k.values[name]
	if !ok {
		return 0, 0, registry.ErrNotExist
	}
	if copy(buf, v.data) != len(v.data) {
		return len(v.data), v.kind, registry.ErrShortBuffer
	}
	return len(v.data), v.kind, nil
}

func (k *testEventKey) set(name string, kind uint32, data []byte) error {
	if k.failWrite == name {
		return windows.ERROR_ACCESS_DENIED
	}
	k.values[name] = testEventValue{kind, bytes.Clone(data)}
	return nil
}

func (k *testEventKey) SetBinaryValue(name string, data []byte) error {
	return k.set(name, registry.BINARY, data)
}

func (k *testEventKey) SetDWordValue(name string, value uint32) error {
	return k.set(name, registry.DWORD, binary.LittleEndian.AppendUint32(nil, value))
}

func (k *testEventKey) SetExpandStringValue(name, value string) error {
	utf, err := windows.UTF16FromString(value)
	if err != nil {
		return err
	}
	data, err := binary.Append(nil, binary.LittleEndian, utf)
	if err != nil {
		return err
	}
	return k.set(name, registry.EXPAND_SZ, data)
}

func TestServiceEventSourcePublicationFailures(t *testing.T) {
	for _, field := range []string{eventMarker, "CustomSource", "EventMessageFile", "TypesSupported"} {
		t.Run(field, func(t *testing.T) {
			source, service := newTestEventKey(), newTestEventKey()
			source.failWrite = field
			if publishEventSource(source, service) == nil || len(service.values) != 0 {
				t.Fatal("partial publication authorized a later removal")
			}
		})
	}
	source, service := newTestEventKey(), newTestEventKey()
	source.failRead = eventMarker
	if publishEventSource(source, service) == nil || len(service.values) != 0 {
		t.Fatal("unreadable source acquired an owner")
	}
	source, service = newTestEventKey(), newTestEventKey()
	service.failWrite = eventMarker
	if publishEventSource(source, service) == nil || len(service.values) != 0 {
		t.Fatal("service marker write failure ignored")
	}
	source, service = newTestEventKey(), newTestEventKey()
	service.failRead = eventMarker
	if publishEventSource(source, service) == nil {
		t.Fatal("service marker readback failure ignored")
	}
}

func TestServiceEventSourceRejectsInvalidServiceMarker(t *testing.T) {
	service := newTestEventKey()
	if _, err := readEventMarker(service, eventProofSize); !errors.Is(err, registry.ErrNotExist) {
		t.Fatal("missing service marker was not reported")
	}
	for _, invalid := range []testEventValue{
		{registry.SZ, make([]byte, eventProofSize)},
		{registry.BINARY, make([]byte, eventGenerationSize)},
		{registry.BINARY, make([]byte, eventProofSize+1)},
	} {
		service.values[eventMarker] = invalid
		if _, err := readEventMarker(service, eventProofSize); err == nil {
			t.Fatal("malformed service marker accepted")
		}
	}
}

func TestServiceEventSourceRemovalRequiresFreshProof(t *testing.T) {
	for _, tc := range []struct {
		name string
		edit func(*testEventKey, []byte)
	}{
		{"unmarked legacy source", func(k *testEventKey, _ []byte) { delete(k.values, eventMarker) }},
		{"wrong installation", func(_ *testEventKey, proof []byte) { proof[0] ^= 1 }},
		{"wrong generation", func(k *testEventKey, _ []byte) { k.values[eventMarker].data[0] ^= 1 }},
		{"different owner or DACL", func(k *testEventKey, _ []byte) { k.info.descriptor = "changed" }},
		{"unknown descriptor", func(k *testEventKey, _ []byte) { k.info.descriptor = "" }},
		{"later write", func(k *testEventKey, _ []byte) { k.info.modified++ }},
		{"concurrent change", func(k *testEventKey, _ []byte) { k.changing = true }},
		{"subkey", func(k *testEventKey, _ []byte) { k.info.children++ }},
		{"extra value", func(k *testEventKey, _ []byte) { k.values["other"] = testEventValue{} }},
		{"changed DWORD", func(k *testEventKey, _ []byte) { k.values["TypesSupported"].data[0] ^= 4 }},
		{"changed message type", func(k *testEventKey, _ []byte) {
			k.values["EventMessageFile"] = testEventValue{registry.SZ, k.values["EventMessageFile"].data}
		}},
		{"malformed message", func(k *testEventKey, _ []byte) {
			v := k.values["EventMessageFile"]
			v.data = append(v.data, 0, 0)
			k.values["EventMessageFile"] = v
		}},
		{"incomplete marker", func(k *testEventKey, _ []byte) { k.values[eventMarker] = testEventValue{registry.BINARY, []byte{1}} }},
		{"metadata read denied", func(k *testEventKey, _ []byte) { k.failRead = "CustomSource" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			source, service := newTestEventKey(), newTestEventKey()
			if err := publishEventSource(source, service); err != nil {
				t.Fatal(err)
			}
			proof, err := readEventMarker(service, eventProofSize)
			if err != nil {
				t.Fatal(err)
			}
			failure := errors.New("delete denied")
			if err = removeMatchingEventSource(source, proof, func() error { return failure }); !errors.Is(err, failure) {
				t.Fatal("verified source did not reach deletion or lost the error")
			}
			tc.edit(source, proof)
			if removeMatchingEventSource(source, proof, func() error { t.Fatal("deleted an unverified source"); return nil }) == nil {
				t.Fatal("no warning for unconfirmed ownership")
			}
		})
	}
}
