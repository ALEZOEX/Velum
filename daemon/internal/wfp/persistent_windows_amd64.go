//go:build wfp_lab

package wfp

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

type objectAPI struct {
	get, owner, add, remove *windows.LazyProc
	missing                 windows.Handle
}

type nativePolicy struct {
	*nativeEngine
	ids     [objectCount]uint64
	plan    *policy
	filters interface {
		filter(int) *filter0
		matchesFilter(int, *filter0) bool
	}
	sid                 *windows.SID
	sd                  *windows.SECURITY_DESCRIPTOR
	free                *windows.LazyProc
	layerAPI, filterAPI objectAPI
}

func (s *nativePolicy) api(slot int) objectAPI {
	if slot == subLayer {
		return s.layerAPI
	}
	return s.filterAPI
}

func (s *nativePolicy) checkOwner(api objectAPI, key *guid) error {
	var sid *windows.SID
	var sd *windows.SECURITY_DESCRIPTOR
	rc, _, _ := api.owner.Call(s.handle, uintptr(unsafe.Pointer(key)), windows.OWNER_SECURITY_INFORMATION,
		uintptr(unsafe.Pointer(&sid)), 0, 0, 0, uintptr(unsafe.Pointer(&sd)))
	if err := status(api.owner, rc); err != nil {
		return err
	}
	if sd == nil {
		return errors.New("BFE returned no security descriptor")
	}
	defer func() { s.free.Call(uintptr(unsafe.Pointer(&sd))) }()
	if sid == nil || !sid.IsValid() || !sid.Equals(s.sid) {
		return errors.New("foreign WFP owner")
	}
	return nil
}

func (s *nativePolicy) lookup(slot int) (bool, error) {
	api := s.api(slot)
	key := &s.plan.keys[slot]
	var object unsafe.Pointer
	rc, _, _ := api.get.Call(s.handle, uintptr(unsafe.Pointer(key)), uintptr(unsafe.Pointer(&object)))
	if uint32(rc) == uint32(api.missing) {
		return false, nil
	}
	if err := status(api.get, rc); err != nil {
		return false, err
	}
	if object == nil {
		return false, errors.New("BFE returned no object")
	}
	defer func() { s.free.Call(uintptr(unsafe.Pointer(&object))) }()
	if err := s.checkOwner(api, key); err != nil {
		return false, err
	}
	if slot == subLayer {
		l := (*subLayer0)(object)
		if !s.plan.matchesLayer(l) {
			want := s.plan.layer()
			return false, fmt.Errorf("foreign WFP sublayer: keyMatch=%t flags=%#x provider=%t zeroProvider=%t weight=%d dataSize=%d stampMatch=%t",
				l.key == want.key, l.flags, l.provider != nil, l.provider != nil && *l.provider == (guid{}), l.weight,
				l.providerData.size, sameBlob(&l.providerData, &want.providerData))
		}
	} else if f := (*filter0)(object); !s.filters.matchesFilter(slot, f) {
		want := s.filters.filter(slot)
		return false, fmt.Errorf("foreign WFP filter: keyMatch=%t layerMatch=%t flags=%#x provider=%t action=%#x weightType=%d conditions=%d dataSize=%d stampMatch=%t",
			f.key == want.key, f.layer == want.layer && f.subLayer == want.subLayer, f.flags, f.provider != nil,
			f.action.kind, f.weight.kind, f.count, f.providerData.size, sameBlob(&f.providerData, &want.providerData))
	} else {
		s.ids[slot] = f.id
	}
	return true, nil
}

func (s *nativePolicy) add(slot int) error {
	p := s.api(slot).add
	var rc uintptr
	if slot == subLayer {
		l := s.plan.layer()
		rc, _, _ = p.Call(s.handle, uintptr(unsafe.Pointer(l)), uintptr(unsafe.Pointer(s.sd)))
		runtime.KeepAlive(l)
	} else {
		f := s.filters.filter(slot)
		rc, _, _ = p.Call(s.handle, uintptr(unsafe.Pointer(f)), uintptr(unsafe.Pointer(s.sd)), 0)
		runtime.KeepAlive(f)
	}
	runtime.KeepAlive(s)
	return status(p, rc)
}

func (s *nativePolicy) remove(slot int) error {
	p := s.api(slot).remove
	rc, _, _ := p.Call(s.handle, uintptr(unsafe.Pointer(&s.plan.keys[slot])))
	return status(p, rc)
}

// Unlike the dynamic tunnel experiment there are no interface permits.
func (s *nativePolicy) commit() error {
	rc, _, _ := s.commitTx.Call(s.handle)
	return status(s.commitTx, rc)
}

func hostedExecutable(name string) (string, error) {
	if _, err := hostedRun(os.Getenv); err != nil {
		return "", err
	}
	exe, err := os.Executable()
	dir := os.Getenv("RUNNER_TEMP")
	if err != nil || !filepath.IsAbs(dir) || len(filepath.VolumeName(dir)) != 2 ||
		!strings.EqualFold(exe, filepath.Join(dir, name)) ||
		!windows.GetCurrentProcessToken().IsElevated() {
		return "", errors.New("expected the elevated probe under RUNNER_TEMP")
	}
	canonical, err := filepath.EvalSymlinks(exe)
	if err != nil || !strings.EqualFold(exe, canonical) {
		return "", errors.New("unexpected WFP executable alias")
	}
	root, err := windows.UTF16PtrFromString(filepath.VolumeName(exe) + string(filepath.Separator))
	if err != nil || windows.GetDriveType(root) != windows.DRIVE_FIXED {
		return "", errors.New("local fixed volume required")
	}
	return exe, nil
}

// Keep the handle open through the operation. Hash the file we checked and
// deny sharing for writes and deletion, including between hash and BFE lookup.
func lockImage(path string) (*os.File, [32]byte, error) {
	canonical, err := filepath.EvalSymlinks(path)
	if err != nil || !strings.EqualFold(path, canonical) {
		return nil, [32]byte{}, errors.New("missing or aliased WFP image")
	}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, [32]byte{}, err
	}
	h, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ, nil, windows.OPEN_EXISTING, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return nil, [32]byte{}, err
	}
	file := os.NewFile(uintptr(h), path)
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &info); err != nil {
		return nil, [32]byte{}, errors.Join(err, file.Close())
	}
	if info.NumberOfLinks != 1 || info.FileAttributes&(windows.FILE_ATTRIBUTE_REPARSE_POINT|windows.FILE_ATTRIBUTE_DIRECTORY) != 0 {
		return nil, [32]byte{}, errors.Join(errors.New("WFP images must be separate regular files"), file.Close())
	}
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return nil, [32]byte{}, errors.Join(err, file.Close())
	}
	return file, [32]byte(hash.Sum(nil)), nil
}

// Every operation reopens BFE and reconstructs its expected objects from the
// current process token, this image's WFP app ID, digest and CI generation.
// No key, PID, path, SID, journal file or filter expression is supplied by a caller.
func runPersistent(ctx context.Context, op operation) error {
	return policySession(ctx, op, nil)
}

func policySession(ctx context.Context, op operation, afterCommit func(*nativePolicy)) error {
	return selfPolicySession(ctx, op, "", 0, afterCommit)
}

// No caller supplies a path or App ID. Every app-only operation still requires
// the original hosted checks. Offline runs always add the loopback condition.
func selfPolicySession(ctx context.Context, op operation, run string, loopback uint64, afterCommit func(*nativePolicy)) (err error) {
	var path string
	if loopback == 0 {
		if run != "" {
			return errors.New("only hosted CI can install the app-only WFP probe")
		}
		run, err = hostedRun(os.Getenv)
		if err != nil {
			return err
		}
		path, err = hostedExecutable(probeName)
		if err != nil {
			return err
		}
		// Recovery can run independently even if the control is gone. Derive
		// the digest locally in every process, including the fallback.
		file, image, lockErr := lockImage(path)
		if lockErr != nil {
			return lockErr
		}
		defer func() { err = errors.Join(err, file.Close()) }()
		run = hostedGeneration(run, image)
	} else {
		if err = offlineEnvironment(os.Environ()); err != nil {
			return err
		}
		path, err = os.Executable()
		if err != nil || !strings.EqualFold(filepath.Base(path), offlineProbe) ||
			!windows.GetCurrentProcessToken().IsElevated() || !strings.HasPrefix(run, "offline/v1-") || afterCommit != nil && op != verify {
			return errors.New("wrong offline WFP probe scope")
		}
	}
	exe, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	u, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return err
	}
	sid := u.User.Sid
	if sid == nil || !sid.IsValid() {
		return errors.New("invalid probe SID")
	}
	owner := sid.String()
	sd, err := windows.SecurityDescriptorFromString("O:" + owner + "G:BAD:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;" + owner + ")")
	if err != nil {
		return err
	}
	title := "Velum hosted application-only block probe v1"
	if loopback != 0 {
		title = "Velum offline loopback restart probe v1"
	}
	label, err := windows.UTF16PtrFromString(title)
	if err != nil {
		return err
	}
	dll := windows.NewLazySystemDLL("fwpuclnt.dll")
	var required []*windows.LazyProc
	proc := func(name string) *windows.LazyProc {
		p := dll.NewProc("Fwpm" + name + "0")
		required = append(required, p)
		return p
	}
	api := func(name string, missing windows.Handle) objectAPI {
		return objectAPI{proc(name + "GetByKey"), proc(name + "GetSecurityInfoByKey"), proc(name + "Add"), proc(name + "DeleteByKey"), missing}
	}
	open, getID := proc("EngineOpen"), proc("GetAppIdFromFileName")
	s := &nativePolicy{
		nativeEngine: &nativeEngine{beginTx: proc("TransactionBegin"), commitTx: proc("TransactionCommit"), abortTx: proc("TransactionAbort"), closeSession: proc("EngineClose")},
		sid:          sid, sd: sd, free: proc("FreeMemory"),
		layerAPI:  api("SubLayer", windows.FWP_E_SUBLAYER_NOT_FOUND),
		filterAPI: api("Filter", windows.FWP_E_FILTER_NOT_FOUND),
	}
	for _, p := range required {
		if err = p.Find(); err != nil {
			return err
		}
	}
	var app *byteBlob
	rc, _, _ := getID.Call(uintptr(unsafe.Pointer(exe)), uintptr(unsafe.Pointer(&app)))
	if err = status(getID, rc); err != nil {
		return err
	}
	defer func() {
		if app != nil {
			s.free.Call(uintptr(unsafe.Pointer(&app)))
		}
	}()
	s.plan, err = newPolicy(app, label, owner, run)
	if err != nil {
		return err
	}
	s.filters = s.plan
	if loopback != 0 {
		s.filters = loopbackPolicy{s.plan, loopback}
	}
	session := session0{display: displayData{name: label}, waitMS: 3000} // non-dynamic
	const rpcAuthnWinNT = 10
	rc, _, _ = open.Call(0, rpcAuthnWinNT, 0, uintptr(unsafe.Pointer(&session)), uintptr(unsafe.Pointer(&s.handle)))
	if err = status(open, rc); err != nil {
		return err
	}
	defer func() { err = errors.Join(err, s.close()); runtime.KeepAlive(s) }()
	if err = transact(ctx, s, op); err == nil && afterCommit != nil {
		afterCommit(s)
	}
	return err
}
