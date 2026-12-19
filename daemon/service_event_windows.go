//go:build windows

package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"log"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc/eventlog"
)

const (
	serviceRegistryPath  = `SYSTEM\CurrentControlSet\Services\` + serviceName
	eventApplicationPath = `SYSTEM\CurrentControlSet\Services\EventLog\Application`
	eventMarker          = "VelumEventSourceV1"
	eventMessageFile     = `%SystemRoot%\System32\EventCreate.exe`
	eventTypes           = eventlog.Info | eventlog.Warning | eventlog.Error
	eventGenerationSize  = 16
	eventProofSize       = eventGenerationSize + 8 + sha256.Size
)

type eventMarkerKey interface {
	GetValue(string, []byte) (int, uint32, error)
	SetBinaryValue(string, []byte) error
}

type eventSourceKey interface {
	eventMarkerKey
	SetDWordValue(string, uint32) error
	SetExpandStringValue(string, string) error
	metadata() (eventSourceMetadata, error)
}

type eventSourceMetadata struct {
	values, children uint32
	modified         int64
	descriptor       string
}

type registryEventSource struct{ registry.Key }

func (k registryEventSource) metadata() (eventSourceMetadata, error) {
	info, err := k.Stat()
	if err != nil {
		return eventSourceMetadata{}, err
	}
	sd, err := windows.GetSecurityInfo(windows.Handle(k.Key), windows.SE_REGISTRY_KEY,
		windows.OWNER_SECURITY_INFORMATION|windows.GROUP_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return eventSourceMetadata{}, err
	}
	return eventSourceMetadata{info.ValueCount, info.SubKeyCount, info.ModTime().UnixNano(), sd.String()}, nil
}

func readEventMarker(k eventMarkerKey, size int) ([]byte, error) {
	b := make([]byte, size)
	n, typ, err := k.GetValue(eventMarker, b)
	if err != nil {
		return nil, err
	}
	if n != size || typ != registry.BINARY {
		return nil, errors.New("invalid event source marker")
	}
	return b, nil
}

// An unmarked legacy source has the same three EventCreate values. Bind a
// fresh generation, last write and security descriptor to this SCM entry.
func eventSourceProof(k eventSourceKey) ([]byte, error) {
	before, err := k.metadata()
	if err != nil {
		return nil, err
	}
	if before.values != 4 || before.children != 0 || before.descriptor == "" {
		return nil, errors.New("unexpected event source layout")
	}
	generation, err := readEventMarker(k, eventGenerationSize)
	if err != nil {
		return nil, err
	}
	message, _ := windows.UTF16FromString(eventMessageFile)
	for _, field := range []struct {
		name string
		typ  uint32
		data any
	}{
		{"CustomSource", registry.DWORD, uint32(1)},
		{"EventMessageFile", registry.EXPAND_SZ, message},
		{"TypesSupported", registry.DWORD, uint32(eventTypes)},
	} {
		want, err := binary.Append(nil, binary.LittleEndian, field.data)
		if err != nil {
			return nil, err
		}
		got := make([]byte, len(want))
		n, typ, err := k.GetValue(field.name, got)
		if err != nil || n != len(want) || typ != field.typ || !bytes.Equal(got, want) {
			return nil, fmt.Errorf("event source field %s does not match", field.name)
		}
	}
	if after, err := k.metadata(); err != nil || after != before {
		return nil, errors.New("event source changed during inspection")
	}
	proof := binary.LittleEndian.AppendUint64(generation, uint64(before.modified))
	descriptor := sha256.Sum256([]byte(before.descriptor))
	return append(proof, descriptor[:]...), nil
}

func publishEventSource(source eventSourceKey, service eventMarkerKey) error {
	var generation [eventGenerationSize]byte
	if _, err := rand.Read(generation[:]); err != nil {
		return err
	}
	if err := source.SetBinaryValue(eventMarker, generation[:]); err != nil {
		return err
	}
	if err := source.SetDWordValue("CustomSource", 1); err != nil {
		return err
	}
	if err := source.SetExpandStringValue("EventMessageFile", eventMessageFile); err != nil {
		return err
	}
	if err := source.SetDWordValue("TypesSupported", eventTypes); err != nil {
		return err
	}
	proof, err := eventSourceProof(source)
	if err != nil || !bytes.Equal(proof[:eventGenerationSize], generation[:]) {
		return errors.New("cannot verify the newly created event source")
	}
	if err := service.SetBinaryValue(eventMarker, proof); err != nil {
		return err
	}
	stored, err := readEventMarker(service, eventProofSize)
	if err != nil || !bytes.Equal(stored, proof) {
		return errors.New("cannot verify service event source marker")
	}
	return nil
}

// Inspect the source key itself. A registry link must never redirect
// ownership validation to a different source.
func openEventSource(app registry.Key) (registry.Key, error) {
	const regOptionOpenLink = 0x8 // REG_OPTION_OPEN_LINK
	name, _ := windows.UTF16PtrFromString(serviceName)
	var h windows.Handle
	err := windows.RegOpenKeyEx(windows.Handle(app), name, regOptionOpenLink, registry.READ, &h)
	return registry.Key(h), err
}

func installServiceEventSource() error {
	service, err := registry.OpenKey(registry.LOCAL_MACHINE, serviceRegistryPath, registry.QUERY_VALUE|registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer service.Close()
	if _, _, err = service.GetValue(eventMarker, nil); !errors.Is(err, registry.ErrNotExist) {
		return errors.New("cannot establish absence of an earlier service marker")
	}
	app, err := registry.OpenKey(registry.LOCAL_MACHINE, eventApplicationPath, registry.READ|registry.CREATE_SUB_KEY)
	if err != nil {
		return err
	}
	defer app.Close()
	if old, err := openEventSource(app); err == nil {
		old.Close()
		return errors.New("pre-existing event source left unchanged")
	} else if !errors.Is(err, registry.ErrNotExist) {
		return err
	}
	source, existing, err := registry.CreateKey(app, serviceName, registry.READ|registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer source.Close()
	if existing {
		return errors.New("event source already exists")
	}
	// As in eventlog.InstallAsEventCreate, write only through the handle
	// returned for a newly created key. Never adopt a partial publication.
	return publishEventSource(registryEventSource{source}, service)
}

func registeredEventProof() ([]byte, error) {
	service, err := registry.OpenKey(registry.LOCAL_MACHINE, serviceRegistryPath, registry.QUERY_VALUE)
	if err != nil {
		return nil, err
	}
	defer service.Close()
	return readEventMarker(service, eventProofSize)
}

func removeServiceEventSource(proof []byte) error {
	app, err := registry.OpenKey(registry.LOCAL_MACHINE, eventApplicationPath, registry.READ|registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer app.Close()
	source, err := openEventSource(app)
	if err != nil {
		return err
	}
	defer source.Close()
	// Keep both keys open. DeleteKey is non-recursive and names only Velum.
	return removeMatchingEventSource(registryEventSource{source}, proof, func() error {
		return registry.DeleteKey(app, serviceName)
	})
}

func removeMatchingEventSource(source eventSourceKey, proof []byte, remove func() error) error {
	current, err := eventSourceProof(source)
	if err != nil || !bytes.Equal(current, proof) {
		return errors.New("event source ownership no longer matches")
	}
	return remove()
}

func deleteServiceRegistration(deleteService func() error) error {
	proof, err := registeredEventProof()
	if deleteErr := deleteService(); deleteErr != nil {
		return deleteErr
	}
	if err == nil {
		err = removeServiceEventSource(proof)
	}
	if err != nil {
		log.Printf("event log source preserved: %v", err)
	}
	return nil
}
