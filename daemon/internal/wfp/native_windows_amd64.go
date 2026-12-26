//go:build wfp_lab

package wfp

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

const probeName = "velum-wfp-probe.exe"

// OpenProbe is restricted to the dedicated test executable in a disposable
// Windows VM. No external path, PID, filter, or global exception is accepted.
// If opening fails and the returned Guard is non-nil, retry its Close.
func OpenProbe(ctx context.Context, tunnelLUID uint64) (*Guard, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if os.Getenv("VELUM_WFP_TEST_VM") != "isolated" {
		return nil, errors.New("WFP lab mode requires explicit opt-in")
	}
	return openDynamicProbe(ctx, tunnelLUID)
}

// Called only after the isolated or hosted lab gate has succeeded.
func openDynamicProbe(ctx context.Context, tunnelLUID uint64) (*Guard, error) {
	path, err := os.Executable()
	if err != nil || !filepath.IsAbs(path) || len(filepath.VolumeName(path)) != 2 ||
		!strings.EqualFold(filepath.Base(path), probeName) {
		return nil, errors.New("only the local WFP lab executable can own this session")
	}
	drive, err := windows.UTF16PtrFromString(filepath.VolumeName(path) + `\`)
	if err != nil || windows.GetDriveType(drive) != windows.DRIVE_FIXED {
		return nil, errors.New("the probe must reside on a fixed local drive")
	}
	adapter, err := tunnelID(tunnelLUID)
	if err != nil {
		return nil, err
	}
	exe, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	key, err := windows.GenerateGUID()
	if err != nil {
		return nil, err
	}
	layerKey := guid{key.Data1, key.Data2, key.Data3, key.Data4}
	label, err := windows.UTF16PtrFromString("Velum isolated WFP probe")
	if err != nil {
		return nil, err
	}

	dll := windows.NewLazySystemDLL("fwpuclnt.dll")
	open := dll.NewProc("FwpmEngineOpen0")
	getID := dll.NewProc("FwpmGetAppIdFromFileName0")
	free := dll.NewProc("FwpmFreeMemory0")
	e := &nativeEngine{
		luid: tunnelLUID, adapter: adapter, freeEvents: free,
		beginTx:      dll.NewProc("FwpmTransactionBegin0"),
		addLayer:     dll.NewProc("FwpmSubLayerAdd0"),
		addRule:      dll.NewProc("FwpmFilterAdd0"),
		commitTx:     dll.NewProc("FwpmTransactionCommit0"),
		abortTx:      dll.NewProc("FwpmTransactionAbort0"),
		closeSession: dll.NewProc("FwpmEngineClose0"),
	}
	// Resolve everything, including rollback and cleanup, before allocation.
	for _, proc := range []*windows.LazyProc{open, getID, free, e.beginTx, e.addLayer, e.addRule, e.commitTx, e.abortTx, e.closeSession} {
		if err := proc.Find(); err != nil {
			return nil, err
		}
	}
	var app *byteBlob
	rc, _, _ := getID.Call(uintptr(unsafe.Pointer(exe)), uintptr(unsafe.Pointer(&app)))
	if err := status(getID, rc); err != nil {
		return nil, err
	}
	if app == nil {
		return nil, errors.New("WFP returned no application ID")
	}
	defer func() { free.Call(uintptr(unsafe.Pointer(&app))) }()
	// Application IDs are borrowed only during synchronous FwpmFilterAdd0
	// calls. The engine copies the data and owns the installed objects.
	session := probeSession(label)
	const rpcAuthnWinNT = 10
	rc, _, _ = open.Call(0, rpcAuthnWinNT, 0, uintptr(unsafe.Pointer(&session)), uintptr(unsafe.Pointer(&e.handle)))
	if err := status(open, rc); err != nil {
		return nil, err
	}
	return install(ctx, e, app, tunnelLUID, layerKey, label)
}

// The caller supplies only the LUID. Confirm the current identity with
// Windows both before allocating a session and just before publication.
func tunnelID(luid uint64) (windows.GUID, error) {
	const ifTypePropVirtual = 53
	row := windows.MibIfRow2{InterfaceLuid: luid}
	if luid == 0 || windows.GetIfEntry2Ex(windows.MibIfEntryNormal, &row) != nil ||
		row.InterfaceLuid != luid || row.InterfaceGuid == (windows.GUID{}) ||
		row.Type != ifTypePropVirtual || row.OperStatus != windows.IfOperStatusUp ||
		windows.UTF16ToString(row.Alias[:]) != "Velum" {
		return windows.GUID{}, errors.New("expected the active Velum virtual adapter LUID")
	}
	return row.InterfaceGuid, nil
}

type nativeEngine struct {
	handle  uintptr
	luid    uint64
	adapter windows.GUID
	// BFE assigns these IDs. Use them only for attributing drop events
	// during this dynamic session, never to look up or delete a policy.
	blockIDs   [objectCount]uint64
	freeEvents *windows.LazyProc

	beginTx, addLayer, addRule      *windows.LazyProc
	commitTx, abortTx, closeSession *windows.LazyProc
}

// WFP reports a DWORD status directly, not via GetLastError.
func status(p *windows.LazyProc, rc uintptr) error {
	if code := uint32(rc); code != 0 {
		return fmt.Errorf("%s: %w", p.Name, syscall.Errno(code))
	}
	return nil
}
func (e *nativeEngine) begin() error {
	rc, _, _ := e.beginTx.Call(e.handle, 0)
	return status(e.beginTx, rc)
}
func (e *nativeEngine) addSubLayer(layer *subLayer0) error {
	rc, _, _ := e.addLayer.Call(e.handle, uintptr(unsafe.Pointer(layer)), 0)
	runtime.KeepAlive(layer)
	return status(e.addLayer, rc)
}
func (e *nativeEngine) addFilter(f *filter0) error {
	var id uint64
	rc, _, _ := e.addRule.Call(e.handle, uintptr(unsafe.Pointer(f)), 0, uintptr(unsafe.Pointer(&id)))
	runtime.KeepAlive(f)
	if err := status(e.addRule, rc); err != nil {
		return err
	}
	if f.action.kind == actionBlock {
		switch f.layer {
		case connect4:
			e.blockIDs[block4] = id
		case connect6:
			e.blockIDs[block6] = id
		default:
			return errors.New("unexpected WFP deny layer")
		}
	}
	return nil
}
func (e *nativeEngine) commit() error {
	if err := checkDropIDs(e.blockIDs); err != nil {
		return err
	}
	current, err := tunnelID(e.luid)
	if err != nil {
		return err
	}
	if current != e.adapter {
		return errors.New("WFP probe interface changed before commit")
	}
	rc, _, _ := e.commitTx.Call(e.handle)
	return status(e.commitTx, rc)
}
func (e *nativeEngine) abort() error {
	rc, _, _ := e.abortTx.Call(e.handle)
	return status(e.abortTx, rc)
}
func (e *nativeEngine) close() error {
	rc, _, _ := e.closeSession.Call(e.handle)
	return status(e.closeSession, rc)
}
