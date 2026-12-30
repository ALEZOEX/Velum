//go:build wfp_lab

package wfp

import (
	"bufio"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/sys/windows"
)

const controlName = "velum-wfp-control.exe"
const ownerReady = "WFP_PROBE_COMMITTED"
const controlOK = "WFP_CONTROL_CONNECTED"
const recovered = "WFP_OWNED_GENERATION_RECOVERED"

// The parent keeps the probe and its control open through final cleanup.
func lockedImage(t *testing.T, path string) [32]byte {
	t.Helper()
	file, image, err := lockImage(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := file.Close(); err != nil {
			t.Errorf("close WFP image: %v", err)
		}
	})
	return image
}

// Exercises only temporary files. No BFE or elevated token required.
func TestProbeImageLock(t *testing.T) {
	path := filepath.Join(t.TempDir(), "probe.bin")
	data := []byte("probe image")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	t.Run("concurrent readers only", func(t *testing.T) {
		want := sha256.Sum256(data)
		if lockedImage(t, path) != want || lockedImage(t, path) != want {
			t.Fatal("probe and recovery session must hash the same bytes")
		}
		writer, err := os.OpenFile(path, os.O_WRONLY, 0)
		if err == nil {
			writer.Close()
			t.Fatal("image opened for writing while locked")
		}
		if !errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
			t.Fatalf("unexpected open error: %v", err)
		}
		if err := os.Remove(path); !errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
			t.Fatalf("expected deletion to fail while locked, got %v", err)
		}
	})
	if err := os.Link(path, path+".link"); err != nil {
		t.Fatal(err)
	}
	if file, _, err := lockImage(path); err == nil {
		file.Close()
		t.Fatal("accepted a hard-linked probe")
	}
	if err := os.Remove(path); err != nil {
		t.Fatalf("image handle leaked: %v", err)
	}
}

func TestHostedOwner(t *testing.T) {
	if os.Getenv("VELUM_WFP_CHILD") != "owner" {
		t.Fatal("owner requires a supervised launch")
	}
	err := policySession(t.Context(), publish, func(*nativePolicy) {
		fmt.Println(ownerReady)
		// The parent must kill this process while its BFE session is open.
		time.Sleep(90 * time.Second)
	})
	t.Fatalf("WFP owner unexpectedly returned: %v", err)
}

// Start with an independently checked session. Then stage the complete
// mutation in a second transaction and wait there for forced termination.
func TestHostedInterruptedWriter(t *testing.T) {
	var initial, mutation operation
	var receipt string
	switch os.Getenv("VELUM_WFP_CHILD") {
	case "stage-publish":
		initial, mutation, receipt = requireClean, publish, "WFP_PUBLISH_STAGED"
	case "stage-remove":
		initial, mutation, receipt = verify, removePublished, "WFP_REMOVE_STAGED"
	default:
		t.Fatal("interrupted writer requires a supervised launch")
	}
	var writeErr error
	err := policySession(t.Context(), initial, func(s *nativePolicy) {
		writer := beforeCommit{s, mutation, func() {
			fmt.Println(receipt)
			time.Sleep(90 * time.Second)
		}}
		writeErr = transact(t.Context(), writer, mutation)
	})
	t.Fatalf("interrupted WFP writer unexpectedly returned: %v", errors.Join(err, writeErr))
}

func checkDatagram(ip netip.Addr, payload []byte, filters *nativePolicy) error {
	if !ip.IsLoopback() {
		return errors.New("hosted datagrams require loopback")
	}
	// Fresh, unconnected sockets force a first send to a new loopback peer.
	// A UDP dial alone cannot demonstrate delivery or an outbound denial.
	network := "udp6"
	if ip.Is4() {
		network = "udp4"
	}
	bind := &net.UDPAddr{IP: ip.AsSlice()}
	receiver, err := net.ListenUDP(network, bind)
	if err != nil {
		return err
	}
	defer receiver.Close()
	sender, err := net.ListenUDP(network, bind)
	if err != nil {
		return err
	}
	defer sender.Close()
	if err := sender.SetWriteDeadline(time.Now().Add(4 * time.Second)); err != nil {
		return err
	}
	var obs datagramObservation
	source := netip.AddrPortFrom(ip, uint16(sender.LocalAddr().(*net.UDPAddr).Port))
	destination := receiver.LocalAddr().(*net.UDPAddr)
	since := eventStamp()
	obs.written, obs.writeErr = sender.WriteToUDP(payload, destination)
	wait := 4 * time.Second
	var wantWriteErr error
	if filters != nil {
		wantWriteErr = windows.WSAEACCES
		wait = 500 * time.Millisecond
	}
	if err := receiver.SetReadDeadline(time.Now().Add(wait)); err != nil {
		return err
	}
	// One extra byte detects a datagram with the right prefix and a suffix.
	buf := make([]byte, len(payload)+1)
	n, from, readErr := receiver.ReadFromUDPAddrPort(buf)
	obs.packet, obs.from, obs.readErr = buf[:n], from, readErr
	if filters != nil && obs.writeErr == nil && obs.written == len(payload) &&
		errors.Is(readErr, os.ErrDeadlineExceeded) {
		slot := block4
		if ip.Is6() {
			slot = block6
		}
		key := dropKey{since, filters.ids[slot], protocolUDP, ip, source.Port(), uint16(destination.Port)}
		if err := requireDrop(filters, key); err != nil {
			return err
		}
		obs.classifiedDrop = true
		fmt.Printf("UDP %s CLASSIFY_DROP matched the verified filter and fresh port pair, no delivery\n", network)
	}
	return obs.check(source, payload, wantWriteErr)
}

func checkLoopback(t *testing.T, filters *nativePolicy) string {
	t.Helper()
	var results []string
	for _, host := range []string{"127.0.0.1", "::1"} {
		ip := netip.MustParseAddr(host)
		family, qtype := "6", dnsmessage.TypeAAAA
		if ip.Is4() {
			family, qtype = "4", dnsmessage.TypeA
		}
		l, err := net.Listen("tcp"+family, net.JoinHostPort(host, "0"))
		if err != nil {
			t.Fatal(err)
		}
		target := l.Addr().String()
		c, dialErr := net.DialTimeout("tcp"+family, target, 4*time.Second)
		if c != nil {
			c.Close()
		}
		if err = l.Close(); err != nil {
			t.Fatal(err)
		}
		tcpResult, udpResult := "connected", "delivered"
		if filters != nil {
			if !errors.Is(dialErr, windows.WSAEACCES) {
				t.Fatalf("expected WSAEACCES for %s, got %v", target, dialErr)
			}
			tcpResult, udpResult = "WSAEACCES", "blocked"
		} else if dialErr != nil {
			t.Fatalf("connection to %s: %v", target, dialErr)
		}
		results = append(results, "tcp"+family+"="+tcpResult)
		if err := checkDatagram(ip, []byte("velum-wfp-udp\n"), filters); err != nil {
			t.Fatalf("UDP to %s: %v", host, err)
		}
		results = append(results, "udp"+family+"="+udpResult)
		// Encode a question locally. No resolver, DNS service or port 53.
		query := dnsmessage.Message{
			Header: dnsmessage.Header{ID: 0x564c, RecursionDesired: true},
			Questions: []dnsmessage.Question{{
				Name: dnsmessage.MustNewName("velum.invalid."), Type: qtype, Class: dnsmessage.ClassINET,
			}},
		}
		wire, err := query.Pack()
		if err != nil {
			t.Fatal(err)
		}
		if err := checkDatagram(ip, wire, filters); err != nil {
			t.Fatalf("DNS question over UDP to %s: %v", host, err)
		}
		results = append(results, "dns-udp"+family+"="+udpResult)
	}
	return strings.Join(results, " ")
}

func TestHostedControl(t *testing.T) {
	if _, err := hostedExecutable(controlName); err != nil {
		t.Fatal(err)
	}
	fmt.Println(controlOK, checkLoopback(t, nil))
}

func hostedReceipts(out []byte) []string {
	var receipts []string
	for line := range strings.Lines(string(out)) {
		if strings.HasPrefix(line, "WFP_") {
			receipts = append(receipts, strings.TrimRight(line, "\r\n"))
		}
	}
	return receipts
}

func control(t *testing.T) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	f := filepath.Join(os.Getenv("RUNNER_TEMP"), controlName)
	out, err := exec.CommandContext(ctx, f, "-test.run=^TestHostedControl$", "-test.v").CombinedOutput()
	receipts := hostedReceipts(out)
	if err != nil || len(receipts) != 1 || !strings.HasPrefix(receipts[0], controlOK+" ") {
		t.Fatalf("independent control failed: %v, %s", err, out)
	}
	fmt.Println(receipts[0])
}

func checkHostedStage(t *testing.T, stage string, denied bool) {
	t.Helper()
	if denied {
		err := policySession(t.Context(), verify, func(s *nativePolicy) {
			fmt.Println("WFP_PROBE", checkLoopback(t, s))
		})
		if err != nil {
			t.Fatal(err)
		}
	} else {
		fmt.Println("WFP_PROBE", checkLoopback(t, nil))
	}
	control(t)
	fmt.Println(stage)
}

func removeHostedGeneration(ctx context.Context) error {
	if err := runPersistent(ctx, removePublished); err != nil {
		return err
	}
	// A second independent session must find no objects at any managed key.
	return runPersistent(ctx, requireClean)
}

func TestHostedCleanup(t *testing.T) {
	if err := verifyHostedFallback(t.Context(), runPersistent); err != nil {
		t.Fatal(err)
	}
	fmt.Println("WFP_CLEAN_BEFORE_FALLBACK")
	fmt.Println("WFP_CLEAN_VERIFIED")
}

// A fresh process must find and remove all three owned objects in a single
// transaction. An already-clean machine cannot pass this recovery check.
func TestHostedRecoverPublished(t *testing.T) {
	if os.Getenv("VELUM_WFP_CHILD") != "recover" {
		t.Fatal("recovery requires a supervised launch")
	}
	if err := removeHostedGeneration(t.Context()); err != nil {
		t.Fatal(err)
	}
	fmt.Println(recovered)
}

func TestHostedOwnerRecovery(t *testing.T) {
	path, err := hostedExecutable(probeName)
	if err != nil {
		t.Fatal(err)
	}
	if lockedImage(t, path) != lockedImage(t, filepath.Join(filepath.Dir(path), controlName)) {
		t.Fatal("hosted WFP probe and control differ")
	}
	if err := runPersistent(t.Context(), requireClean); err != nil {
		t.Fatal(err)
	}
	registerHostedFallback(t)
	killHostedChild(t, path, "TestHostedInterruptedWriter", "stage-publish", "WFP_PUBLISH_STAGED", nil)
	if err := runPersistent(t.Context(), requireClean); err != nil {
		t.Fatal(err)
	}
	checkHostedStage(t, "WFP_INTERRUPTED_PUBLISH_CLEAN", false)
	killHostedOwner(t, path, nil)
	fmt.Println("WFP_RECOVERY_OWNER_KILLED")
	// The next process must still find the complete generation after an
	// interrupted removal. Finish and close this session before launching it.
	var original [objectCount]uint64
	rollbackErr := errors.New("WFP removal rollback was skipped")
	if err := policySession(t.Context(), verify, func(s *nativePolicy) {
		original = s.ids
		rollbackErr = exerciseRemovalRollback(t.Context(), s)
	}); err != nil || rollbackErr != nil {
		t.Fatal(errors.Join(err, rollbackErr))
	}
	fmt.Println("WFP_PARTIAL_REMOVAL_ABORTED")
	killHostedChild(t, path, "TestHostedInterruptedWriter", "stage-remove", "WFP_REMOVE_STAGED", nil)
	if err := policySession(t.Context(), verify, func(s *nativePolicy) {
		if s.ids != original {
			t.Fatal("filter IDs changed after interrupted removal")
		}
		fmt.Println("WFP_PROBE", checkLoopback(t, s))
	}); err != nil {
		t.Fatal(err)
	}
	control(t)
	fmt.Println("WFP_INTERRUPTED_REMOVAL_BLOCKED")
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "-test.run=^TestHostedRecoverPublished$", "-test.v")
	cmd.Env = append(os.Environ(), "VELUM_WFP_CHILD=recover")
	out, err := cmd.CombinedOutput()
	receipts := hostedReceipts(out)
	if err != nil || len(receipts) != 1 || receipts[0] != recovered {
		t.Fatalf("independent recovery failed: %v, %s", err, out)
	}
	fmt.Println(receipts[0])
	checkHostedStage(t, "WFP_RECOVERY_CONNECTIONS_RESTORED", false)
}

func TestHostedPersistentProbe(t *testing.T) {
	path, err := hostedExecutable(probeName)
	if err != nil {
		t.Fatal(err)
	}
	if lockedImage(t, path) != lockedImage(t, filepath.Join(filepath.Dir(path), controlName)) {
		t.Fatal("hosted WFP probe and control differ")
	}
	if err = runPersistent(t.Context(), requireClean); err != nil {
		t.Fatal(err)
	}
	checkHostedStage(t, "WFP_BASELINE_OK", false)
	// A TCP reset in the live-owner phase must not be counted again after
	// owner death. Both batches have to transfer bytes before publication.
	used := make(map[heldTuple]bool)
	alive := prepareHeld(t, "ALIVE", used)
	dead := prepareHeld(t, "DEAD", used)
	registerHostedFallback(t)
	killHostedOwner(t, path, func() {
		checkHostedStage(t, "WFP_OWNER_ALIVE_BLOCKED", true)
		alive()
	})
	checkHostedStage(t, "WFP_OWNER_DEAD_BLOCKED", true)
	dead()
	if err = removeHostedGeneration(t.Context()); err != nil {
		t.Fatal(err)
	}
	checkHostedStage(t, "WFP_CONNECTIONS_RESTORED", false)
}

func registerHostedFallback(t *testing.T) {
	t.Helper()
	t.Cleanup(func() {
		// Give recovery its own time budget even if the entry check times out.
		run := func(parent context.Context, op operation) error {
			ctx, cancel := context.WithTimeout(parent, 15*time.Second)
			defer cancel()
			return runPersistent(ctx, op)
		}
		if err := verifyHostedFallback(context.Background(), run); err != nil {
			t.Errorf("final WFP recovery: %v", err)
			return
		}
		fmt.Println("WFP_CLEAN_BEFORE_TEST_FALLBACK")
	})
}

func killHostedOwner(t *testing.T, path string, whileAlive func()) {
	t.Helper()
	killHostedChild(t, path, "TestHostedOwner", "owner", ownerReady, whileAlive)
}

func killHostedChild(t *testing.T, path, test, role, receipt string, whileAlive func()) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 45*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "-test.run=^"+test+"$", "-test.v")
	cmd.Env = append(os.Environ(), "VELUM_WFP_CHILD="+role)
	cmd.Stderr = os.Stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	}()
	scanner := bufio.NewScanner(stdout)
	ready := false
	for scanner.Scan() {
		if scanner.Text() == receipt {
			ready = true
			break
		}
		t.Log(scanner.Text())
	}
	if !ready {
		if err := scanner.Err(); err != nil {
			t.Fatalf("read WFP %s readiness: %v", role, err)
		}
		if err := errors.Join(cmd.Wait(), ctx.Err()); err != nil {
			t.Fatalf("WFP %s exited before %s: %v", role, receipt, err)
		}
		t.Fatalf("WFP %s exited without %s", role, receipt)
	}
	if whileAlive != nil {
		whileAlive()
	}
	if err = cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	var exit *exec.ExitError
	if err = cmd.Wait(); !errors.As(err, &exit) || ctx.Err() != nil {
		t.Fatalf("%s termination: %v", role, errors.Join(err, ctx.Err()))
	}
}
