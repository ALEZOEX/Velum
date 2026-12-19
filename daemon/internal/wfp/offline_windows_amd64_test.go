//go:build wfp_lab

package wfp

import (
	"context"
	"crypto/sha256"
	"debug/pe"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

var (
	offlinePhase = flag.String("wfp-offline", "", "disposable VM only: before-windows, before-bfe, after-windows, after-bfe or cleanup")
	receiptFlag  = flag.String("wfp-receipt", "", "exact console receipt from the preceding offline WFP probe")
)

// The snapshot and physical isolation remain the operator's responsibility.
func offlineLoopback() (uint64, error) {
	var luid uint64
	links, err := net.Interfaces()
	if err != nil {
		return 0, err
	}
	for _, link := range links {
		if link.Flags&net.FlagUp == 0 {
			continue
		}
		row := windows.MibIfRow2{InterfaceIndex: uint32(link.Index)}
		if link.Flags&net.FlagLoopback == 0 || luid != 0 ||
			windows.GetIfEntry2Ex(windows.MibIfEntryNormal, &row) != nil ||
			row.Type != windows.IF_TYPE_SOFTWARE_LOOPBACK || row.OperStatus != windows.IfOperStatusUp ||
			row.InterfaceLuid == 0 {
			return 0, errors.New("expected only the Windows software loopback interface")
		}
		luid = row.InterfaceLuid
	}
	if luid == 0 {
		return 0, errors.New("missing loopback LUID")
	}
	return luid, nil
}

func requireOfflineVM(t *testing.T) {
	t.Helper()
	if err := offlineEnvironment(os.Environ()); err != nil {
		t.Fatal(err)
	}
	var session, mode uint32
	var process, native uint16
	if !windows.GetCurrentProcessToken().IsElevated() ||
		windows.IsWow64Process2(windows.CurrentProcess(), &process, &native) != nil ||
		process != pe.IMAGE_FILE_MACHINE_UNKNOWN || native != pe.IMAGE_FILE_MACHINE_AMD64 ||
		windows.ProcessIdToSessionId(windows.GetCurrentProcessId(), &session) != nil ||
		session == 0 || session == ^uint32(0) || session != windows.WTSGetActiveConsoleSessionId() ||
		windows.GetConsoleMode(windows.Stdin, &mode) != nil {
		t.Fatal("requires an elevated native Windows x64 process at the active local console")
	}
	bios, err := registry.OpenKey(registry.LOCAL_MACHINE, `HARDWARE\DESCRIPTION\System\BIOS`, registry.QUERY_VALUE)
	if err != nil {
		t.Fatal(err)
	}
	defer bios.Close()
	product, _, err := bios.GetStringValue("SystemProductName")
	if err != nil {
		t.Fatal(err)
	}
	vendor, _, err := bios.GetStringValue("SystemManufacturer")
	if err != nil {
		t.Fatal(err)
	}
	model := strings.ToLower(vendor + " " + product)
	for _, allowed := range []string{"virtual machine", "vmware", "virtualbox", "kvm", "qemu", "virtual platform", "hvm domu"} {
		if strings.Contains(model, allowed) {
			return
		}
	}
	t.Fatal("unrecognized VM firmware")
}

// Keep both images open without sharing write/delete through the last check.
func lockedImage(t *testing.T, path string) [32]byte {
	t.Helper()
	canonical, err := filepath.EvalSymlinks(path)
	if err != nil || !strings.EqualFold(path, canonical) {
		t.Fatal("missing or aliased offline WFP image")
	}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		t.Fatal(err)
	}
	h, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ, nil, windows.OPEN_EXISTING, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		t.Fatal(err)
	}
	file := os.NewFile(uintptr(h), path)
	t.Cleanup(func() { _ = file.Close() })
	var info windows.ByHandleFileInformation
	if windows.GetFileInformationByHandle(h, &info) != nil || info.NumberOfLinks != 1 ||
		info.FileAttributes&(windows.FILE_ATTRIBUTE_REPARSE_POINT|windows.FILE_ATTRIBUTE_DIRECTORY) != 0 {
		t.Fatal("offline WFP images must be separate regular files")
	}
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		t.Fatal(err)
	}
	return [32]byte(hash.Sum(nil))
}

func offlineImages(t *testing.T, name string) (string, [32]byte) {
	t.Helper()
	requireOfflineVM(t)
	base, err := windows.KnownFolderPath(windows.FOLDERID_ProgramFiles, windows.KF_FLAG_DEFAULT)
	if err != nil || !filepath.IsAbs(base) || len(filepath.VolumeName(base)) != 2 {
		t.Fatal("expected local Program Files")
	}
	dir := filepath.Join(base, "Velum-WFP-Offline")
	self, err := os.Executable()
	if err != nil || !strings.EqualFold(self, filepath.Join(dir, name)) {
		t.Fatal("unexpected offline WFP executable")
	}
	root, err := windows.UTF16PtrFromString(filepath.VolumeName(dir) + `\`)
	if err != nil || windows.GetDriveType(root) != windows.DRIVE_FIXED {
		t.Fatal("fixed local drive required")
	}
	witness := filepath.Join(dir, offlineWitness)
	hash := lockedImage(t, filepath.Join(dir, offlineProbe))
	if lockedImage(t, witness) != hash {
		t.Fatal("offline WFP witness and probe differ")
	}
	return witness, hash
}

// Read-only service status. A changed PID alone is insufficient evidence.
func bfeStarted() (uint64, error) {
	manager, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return 0, err
	}
	defer windows.CloseServiceHandle(manager)
	name, _ := windows.UTF16PtrFromString("BFE")
	service, err := windows.OpenService(manager, name, windows.SERVICE_QUERY_STATUS)
	if err != nil {
		return 0, err
	}
	defer windows.CloseServiceHandle(service)
	var state windows.SERVICE_STATUS_PROCESS
	var needed uint32
	if err = windows.QueryServiceStatusEx(service, windows.SC_STATUS_PROCESS_INFO, (*byte)(unsafe.Pointer(&state)), uint32(unsafe.Sizeof(state)), &needed); err != nil {
		return 0, err
	}
	if state.CurrentState != windows.SERVICE_RUNNING || state.ProcessId == 0 {
		return 0, errors.New("BFE must already be running")
	}
	host, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, state.ProcessId)
	if err != nil {
		return 0, err
	}
	defer windows.CloseHandle(host)
	var born, exit, kernel, user windows.Filetime
	if err = windows.GetProcessTimes(host, &born, &exit, &kernel, &user); err != nil {
		return 0, err
	}
	return uint64(born.HighDateTime)<<32 | uint64(born.LowDateTime), nil
}

func currentEpoch() (restartEpoch, error) {
	// SYSTEM_BOOT_ENVIRONMENT_INFORMATION starts with the 16-byte BootIdentifier.
	var info struct {
		identifier [16]byte
		firmware   uint32
		flags      uint64
	}
	var n uint32
	err := windows.NtQuerySystemInformation(windows.SystemBootEnvironmentInformation,
		unsafe.Pointer(&info), uint32(unsafe.Sizeof(info)), &n)
	if err != nil || n != uint32(unsafe.Sizeof(info)) {
		return restartEpoch{}, errors.New("Windows boot identifier unavailable")
	}
	start, err := bfeStarted()
	return restartEpoch{info.identifier, start}, err
}

const offlineControlOK = "WFP_OFFLINE_CONTROL tcp4=connected udp4=delivered dns-udp4=delivered tcp6=connected udp6=delivered dns-udp6=delivered"

func TestOfflineControl(t *testing.T) {
	if *offlinePhase != "control" || *receiptFlag != "" {
		t.Fatal("only the offline witness can run the positive control")
	}
	offlineImages(t, offlineWitness)
	if _, err := offlineLoopback(); err != nil {
		t.Fatal(err)
	}
	fmt.Println("WFP_OFFLINE_CONTROL", checkLoopback(t, nil))
}

func offlineStage(t *testing.T, witness, stage string, filters *nativePolicy) {
	t.Helper()
	fmt.Println("WFP_OFFLINE_PROBE", checkLoopback(t, filters))
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, witness, "-test.run=^TestOfflineControl$", "-test.v", "-wfp-offline=control")
	cmd.Stdin = os.Stdin
	out, err := cmd.CombinedOutput()
	var evidence []string
	for line := range strings.Lines(string(out)) {
		if strings.HasPrefix(line, "WFP_") {
			evidence = append(evidence, strings.TrimRight(line, "\r\n"))
		}
	}
	if err != nil || len(evidence) != 1 || evidence[0] != offlineControlOK {
		t.Fatalf("offline witness failed: %v, %s", err, out)
	}
	fmt.Println(evidence[0])
	fmt.Println(stage)
}

func TestOfflineRestart(t *testing.T) {
	if flag.Lookup("test.run").Value.String() != "^TestOfflineRestart$" ||
		flag.Lookup("test.count").Value.String() != "1" || *offlinePhase == "" {
		t.Fatal("select only TestOfflineRestart, once, and specify -wfp-offline")
	}
	witness, image := offlineImages(t, offlineProbe)
	name, _ := windows.UTF16PtrFromString("Global\\Velum-WFP-Offline-v1")
	// A second controller must not publish, verify or remove during a phase.
	lock, err := windows.CreateMutex(nil, false, name)
	if lock != 0 {
		t.Cleanup(func() { _ = windows.CloseHandle(lock) })
	}
	if err != nil {
		t.Fatalf("cannot reserve the offline WFP probe: %v", err)
	}
	luid, err := offlineLoopback()
	if err != nil {
		t.Fatal(err)
	}
	phase := *offlinePhase
	var epoch restartEpoch
	if phase != "cleanup" {
		epoch, err = currentEpoch()
		if err != nil {
			t.Fatal(err)
		}
	}
	receipt, err := offlineReceipt(phase, *receiptFlag, epoch)
	if err != nil {
		t.Fatal(err)
	}
	run := offlineGeneration(receipt, image, luid)
	session := func(ctx context.Context, op operation) error {
		if current, err := offlineLoopback(); err != nil || current != luid {
			return errors.New("offline WFP loopback scope changed")
		}
		return selfPolicySession(ctx, op, run, luid, nil)
	}
	must := func(op operation) {
		t.Helper()
		if err := session(t.Context(), op); err != nil {
			t.Fatal(err)
		}
	}
	stable := func() {
		t.Helper()
		if now, err := currentEpoch(); err != nil || now != epoch {
			t.Fatal("Windows boot or BFE host changed during the phase")
		}
	}
	blockedStage := func(stage string) {
		if err := selfPolicySession(t.Context(), verify, run, luid, func(s *nativePolicy) {
			offlineStage(t, witness, stage, s)
		}); err != nil {
			t.Fatal(err)
		}
	}
	// Arm the fallback only around our own publish or after strict re-entry
	// validation. An early after, stale receipt or foreign object never arms it.
	fallback := false
	t.Cleanup(func() {
		if fallback {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			if err := session(ctx, recoverPolicy); err != nil {
				t.Errorf("offline WFP fallback cleanup failed: %v", err)
			} else if err := session(ctx, requireClean); err != nil {
				t.Errorf("offline WFP fallback cleanup unconfirmed: %v", err)
			}
		}
	})
	fmt.Printf("WFP_OFFLINE_IMAGE %x\n", image)
	switch phase {
	case "before-windows", "before-bfe":
		must(requireClean)
		offlineStage(t, witness, "WFP_OFFLINE_BASELINE_OK", nil)
		stable()
		// Record this before publishing so even a hard interruption can be
		// followed by explicit, generation-checked cleanup without a restart.
		fmt.Println("WFP_OFFLINE_RECEIPT", receipt)
		fallback = true
		must(publish)
		must(verify)
		blockedStage("WFP_OFFLINE_BLOCKED_BEFORE")
		stable()
		must(verify)
		fmt.Println("WFP_OFFLINE_READY", phase)
		fallback = false // Deliberately retain only the verified policy.
		return
	case "after-windows", "after-bfe":
		must(verify)
		fallback = true
		blockedStage("WFP_OFFLINE_BLOCKED_AFTER")
		stable()
	case "cleanup":
		// No restart evidence and no success marker for the restart experiment.
	default:
		t.Fatal("unsupported offline WFP phase")
	}
	must(removePublished)
	must(requireClean) // New BFE session, fresh read of all three keys.
	fallback = false
	offlineStage(t, witness, "WFP_OFFLINE_RESTORED", nil)
	must(requireClean)
	if phase == "cleanup" {
		fmt.Println("WFP_OFFLINE_EMERGENCY_CLEAN")
		return
	}
	stable()
	fmt.Println("WFP_OFFLINE_RESTART_VERIFIED", phase)
}
