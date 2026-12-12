//go:build wireguardlab

package wireguardprofile

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// Reject direct invocation before touching links or starting a core. The wrapper
// is unprivileged, and the fresh namespaces must all belong to its own userns.
func isolatedLoopback(t *testing.T) {
	t.Helper()
	mapping, err := os.ReadFile("/proc/self/uid_map")
	parts := strings.Fields(string(mapping))
	if err != nil || os.Getpid() != 1 || os.Geteuid() != 0 || len(parts) != 3 || parts[0] != "0" || parts[2] != "1" {
		t.Fatal("requires the isolated unprivileged test wrapper")
	}
	if uid, err := strconv.Atoi(parts[1]); err != nil || uid <= 0 {
		t.Fatal("invalid user namespace mapping")
	}
	user, err := os.Stat("/proc/self/ns/user")
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"net", "mnt", "pid"} {
		path := "/proc/self/ns/" + name
		current, err := os.Readlink(path)
		host := os.Getenv("WG_HOST_" + strings.ToUpper(name))
		if err != nil || host == "" || current == host {
			t.Fatalf("missing private %s namespace", name)
		}
		ns, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		fd, err := unix.IoctlRetInt(int(ns.Fd()), unix.NS_GET_USERNS)
		ns.Close()
		if err != nil {
			t.Fatal(err)
		}
		owner := os.NewFile(uintptr(fd), "owner")
		info, err := owner.Stat()
		owner.Close()
		if err != nil || !os.SameFile(user, info) {
			t.Fatalf("unexpected owner of %s namespace", name)
		}
	}
	links, err := net.Interfaces()
	if err != nil || len(links) != 1 || links[0].Name != "lo" || links[0].Flags&net.FlagUp != 0 {
		t.Fatal("expected only a fresh loopback")
	}
	if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mount("tmpfs", "/run", "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, "mode=0700"); err != nil {
		t.Fatal(err)
	}
	t.Chdir("/run")
	for _, args := range [][]string{{"link", "set", "lo", "up"}, {"address", "add", "198.18.0.2/32", "dev", "lo"}} {
		if err := exec.Command("ip", args...).Run(); err != nil {
			t.Fatal("cannot configure isolated loopback", err)
		}
	}
	for _, host := range []string{"10.77.0.1", "fd20::1"} {
		conn, err := net.DialTimeout("udp", net.JoinHostPort(host, "18088"), time.Second)
		if conn != nil {
			conn.Close()
		}
		if !errors.Is(err, unix.ENETUNREACH) {
			t.Fatalf("expected no OS route to %s, got %v", host, err)
		}
	}
}

// Forward only between the local WireGuard processes. This socket sees the
// outer datagrams and can interrupt their delivery without stopping either core.
type labLink struct {
	paused                  atomic.Bool
	sent, received, dropped atomic.Uint64
}

func relay(t *testing.T) *labLink {
	link := new(labLink)
	ip := net.IPv4(198, 18, 0, 2)
	server := &net.UDPAddr{IP: ip, Port: 51821}
	socket, err := net.ListenUDP("udp4", &net.UDPAddr{IP: ip, Port: 51820})
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	t.Cleanup(func() { socket.Close(); <-done })
	go func() {
		defer close(done)
		var client *net.UDPAddr
		buf := make([]byte, 65535)
		for {
			n, from, err := socket.ReadFromUDP(buf)
			if err != nil {
				if !errors.Is(err, net.ErrClosed) {
					t.Errorf("relay read: %v", err)
				}
				return
			}
			if !from.IP.Equal(ip) {
				continue
			}
			if link.paused.Load() {
				link.dropped.Add(1)
				continue
			}
			dst := server
			if from.Port == server.Port {
				if client == nil {
					continue
				}
				link.received.Add(1)
				dst = client
			} else {
				client = from
				link.sent.Add(1)
			}
			if _, err := socket.WriteToUDP(buf[:n], dst); err != nil && !errors.Is(err, net.ErrClosed) {
				t.Errorf("relay write: %v", err)
				return
			}
		}
	}()
	return link
}

func startBox(t *testing.T, core string, config map[string]any, port int) func() {
	t.Helper()
	config["log"] = map[string]bool{"disabled": true}
	data, err := json.Marshal(config)
	if err != nil {
		t.Fatal("lab configuration encoding failed")
	}
	// Keys never enter argv, files or captured diagnostic output.
	cmd := exec.CommandContext(t.Context(), core, "run", "-c", "stdin")
	cmd.Stdin = bytes.NewReader(data)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { cmd.Wait(); close(done) }()
	stop := sync.OnceFunc(func() { cmd.Process.Kill(); <-done })
	t.Cleanup(stop)
	for until := time.Now().Add(4 * time.Second); time.Now().Before(until); time.Sleep(20 * time.Millisecond) {
		select {
		case <-done:
			t.Fatal("sing-box exited during startup")
		default:
		}
		raw, err := os.ReadFile("/proc/net/udp")
		if err != nil {
			t.Fatal(err)
		}
		for _, row := range strings.Split(string(raw), "\n") {
			fields := strings.Fields(row)
			if len(fields) > 1 && strings.HasSuffix(fields[1], fmt.Sprintf(":%04X", port)) {
				return stop
			}
		}
	}
	t.Fatalf("sing-box listener %d did not start", port)
	return nil
}

// The receiving endpoint maps its own tunnel addresses to loopback. Only
// listen on the expected family and require a fresh nonce in both directions.
func transfer(t *testing.T, network, origin, inbound string, blocked bool) {
	t.Helper()
	until := time.Now().Add(3 * time.Second)
	if blocked {
		until = time.Now().Add(600 * time.Millisecond)
	}
	nonce := make([]byte, 48)
	rand.Read(nonce)
	buf := make([]byte, len(nonce)+1)
	var udp net.PacketConn
	var tcp *net.TCPListener
	var err error
	if network == "udp" {
		udp, err = net.ListenPacket(network, origin)
		if err != nil {
			t.Fatal(err)
		}
		defer udp.Close()
		udp.SetReadDeadline(until)
	} else {
		addr, e := net.ResolveTCPAddr(network, origin)
		if e != nil {
			t.Fatal(e)
		}
		tcp, err = net.ListenTCP(network, addr)
		if err != nil {
			t.Fatal(err)
		}
		defer tcp.Close()
		tcp.SetDeadline(until)
	}
	probe, err := net.DialTimeout(network, inbound, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer probe.Close()
	probe.SetDeadline(until)
	if _, err := probe.Write(nonce); err != nil {
		t.Fatal(err)
	}
	if udp != nil {
		n, from, err := udp.ReadFrom(buf)
		if blocked {
			if !os.IsTimeout(err) {
				t.Fatal("blocked datagram reached origin or socket failed")
			}
			return
		}
		if err != nil || !bytes.Equal(buf[:n], nonce) {
			t.Fatalf("UDP to %s failed: %v", origin, err)
		}
		if _, err := udp.WriteTo(nonce, from); err != nil {
			t.Fatal(err)
		}
	} else {
		accepted, err := tcp.AcceptTCP()
		if err != nil {
			t.Fatalf("TCP to %s failed: %v", origin, err)
		}
		defer accepted.Close()
		accepted.SetDeadline(until)
		if _, err := io.ReadFull(accepted, buf[:len(nonce)]); err != nil || !bytes.Equal(buf[:len(nonce)], nonce) {
			t.Fatal("TCP nonce mismatch", err)
		}
		if _, err := accepted.Write(nonce); err != nil {
			t.Fatal(err)
		}
	}
	clear(buf)
	if _, err := io.ReadFull(probe, buf[:len(nonce)]); err != nil || !bytes.Equal(buf[:len(nonce)], nonce) {
		t.Fatalf("%s reply from %s failed: %v", network, origin, err)
	}
}

func TestWireGuardLab(t *testing.T) {
	isolatedLoopback(t)
	core := os.Getenv("VELUM_WG_CORE")
	if !filepath.IsAbs(core) {
		t.Fatal("expected absolute sing-box path")
	}
	version, err := exec.CommandContext(t.Context(), core, "version").Output()
	if err != nil || !bytes.HasPrefix(version, []byte("sing-box version 1.12.12\n")) || !bytes.Contains(version, []byte("with_wireguard")) || !bytes.Contains(version, []byte("with_gvisor")) {
		t.Fatal("expected sing-box 1.12.12 with_wireguard,with_gvisor")
	}
	generate := func() *ecdh.PrivateKey {
		k, err := ecdh.X25519().GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		return k
	}
	encode := base64.StdEncoding.EncodeToString
	clientKey, serverKey := generate(), generate()
	psk := make([]byte, 32)
	rand.Read(psk)
	link := relay(t)
	startBox(t, core, map[string]any{
		"endpoints": []any{map[string]any{
			"type": "wireguard", "tag": "server", "system": false, "listen_port": 51821,
			"address": []string{"10.77.0.1/32", "fd20::1/128"}, "private_key": encode(serverKey.Bytes()),
			"peers": []any{map[string]any{
				"public_key": encode(clientKey.PublicKey().Bytes()), "pre_shared_key": encode(psk), "allowed_ips": []string{"10.77.0.2/32", "fd20::2/128"},
			}},
		}},
		"outbounds": []any{map[string]string{"type": "direct", "tag": "local"}},
		"route":     map[string]string{"final": "local"},
	}, 51821)
	const input = `[Interface]
PrivateKey=%s
Address=10.77.0.2/32,fd20::2/128
[Peer]
PublicKey=%s
PresharedKey=%s
Endpoint=198.18.0.2:51820
AllowedIPs=10.77.0.1/32,fd20::1/128
`
	client := func(shared []byte) func() {
		profile, err := Parse([]byte(fmt.Sprintf(input,
			encode(clientKey.Bytes()), encode(serverKey.PublicKey().Bytes()), encode(shared))))
		if err != nil {
			t.Fatal(err)
		}
		raw, err := profile.EndpointJSON("client")
		if err != nil {
			t.Fatal(err)
		}
		return startBox(t, core, map[string]any{
			"endpoints": []json.RawMessage{raw},
			"inbounds": []any{
				map[string]any{"type": "direct", "listen": "127.0.0.1", "listen_port": 18080, "override_address": "10.77.0.1", "override_port": 18088},
				map[string]any{"type": "direct", "listen": "127.0.0.1", "listen_port": 18081, "override_address": "fd20::1", "override_port": 18088},
			},
			"route": map[string]string{"final": "client"},
		}, 18080)
	}
	const in4, in6 = "127.0.0.1:18080", "127.0.0.1:18081"
	const out4, out6 = "127.0.0.1:18088", "[::1]:18088"
	wrong := bytes.Clone(psk)
	wrong[0] ^= 1
	stop := client(wrong)
	transfer(t, "udp", out4, in4, true)
	stop()
	if link.sent.Load() == 0 || link.received.Load() == 0 {
		t.Fatalf("missing WireGuard exchange: %d / %d", link.sent.Load(), link.received.Load())
	}
	t.Log("wrong preshared key: handshake traffic, no payload at origin")
	client(psk)
	traffic := func() {
		beforeSent, beforeReceived := link.sent.Load(), link.received.Load()
		for _, kind := range []string{"tcp", "udp"} {
			transfer(t, kind, out4, in4, false)
			transfer(t, kind, out6, in6, false)
		}
		if link.sent.Load() <= beforeSent || link.received.Load() <= beforeReceived {
			t.Fatal("missing outer WireGuard traffic")
		}
	}
	traffic()
	t.Log("IPv4 and IPv6 TCP/UDP nonces returned")
	link.paused.Store(true)
	transfer(t, "udp", out6, in6, true)
	if link.dropped.Load() == 0 {
		t.Fatal("no outer datagram blocked")
	}
	link.paused.Store(false)
	traffic()
	t.Logf("TCP/UDP restored without restarting either peer, outer packets sent %d received %d blocked %d", link.sent.Load(), link.received.Load(), link.dropped.Load())
}
