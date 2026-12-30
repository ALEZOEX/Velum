//go:build linux

package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// Only the administrator can install or release an OUTPUT lock. The service
// can only bind a live F2 tunnel to the exact previously authorised transport.
const guardHelper = "/usr/local/lib/velum/velum_guard.py"

type guardPlan struct {
	Profile   string     `json:"profile"`
	Interface string     `json:"interface"`
	Endpoint  netip.Addr `json:"endpoint"`
	Protocol  string     `json:"protocol"`
	Port      uint16     `json:"port"`
}

func guardProfile(uri string) string {
	h := sha256.Sum256([]byte(uri))
	return hex.EncodeToString(h[:])
}

func guardTransport(out map[string]any) (string, uint16, bool) {
	port, ok := out["server_port"].(int)
	if !ok || port < 1 || port > 65535 {
		return "", 0, false
	}
	network := "tcp"
	switch out["type"] {
	case "wireguard", "hysteria2":
		network = "udp"
	case "vless":
		if transport, ok := out["xhttp_network"].(string); ok {
			network = transport
		}
	case "trojan", "vmess", "http", "socks", "shadowsocks":
		// Only the TCP path is covered. Separate UDP relays stay blocked.
	default:
		return "", 0, false
	}
	return network, uint16(port), network == "tcp" || network == "udp"
}

func (s *service) killSwitchVersion() int {
	if s.tun && s.serviceMode == "systemd" && os.Geteuid() == 0 {
		return 1
	}
	return 0
}

func (s *service) guardIdle() (uint64, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.controlGeneration, !s.closing && !s.starting && s.state == "disconnected" && s.cmd == nil && s.xrayCmd == nil && s.desired == nil && s.tunLife == nil && s.tunCleanupErr == nil
}

// Does not mutate network state, return the URI, or pass credentials to
// pkexec. The helper independently validates the selected physical path.
func (s *service) handleGuardPlan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	fail := func(message string) {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(map[string]string{"error": message})
	}
	var body struct {
		URI      string `json:"uri"`
		Settings struct {
			Mode      string `json:"mode"`
			Interface string `json:"interface"`
		} `json:"settings"`
	}
	if decodeBody(w, r, &body) != nil || body.Settings.Mode != "tun" || !s.tun || os.Geteuid() != 0 || body.URI == "" {
		fail("Нужны служба Linux, режим TUN и профиль сервера")
		return
	}
	generation, idle := s.guardIdle()
	if !idle || tunGuardJournalState() != "absent" {
		fail("Сначала отключите VPN и проверьте состояние Kill Switch")
		return
	}
	req := ConnectRequest{URI: body.URI, Settings: ConnectionSettings{Mode: "tun", Interface: body.Settings.Interface}}
	out, err := endpointOutbound(req.URI)
	network, port, ok := guardTransport(out)
	if err != nil || !ok {
		fail("Этот профиль не поддерживается фильтром")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	pin, err := s.prepareEndpoint(ctx, req)
	if err != nil || pin == nil {
		fail("Не удалось определить адрес сервера и исходящий интерфейс")
		return
	}
	defer pin.cancel()
	if pin.guardChecksum != "" || !guardInterface.MatchString(pin.Interface) || pin.Interface == "lo" || validateEndpointPhysicalRoute(pin.IP, pin.Interface) != nil || ctx.Err() != nil {
		fail("Не удалось проверить физический маршрут")
		return
	}
	if next, stillIdle := s.guardIdle(); !stillIdle || next != generation || tunGuardJournalState() != "absent" {
		fail("Состояние изменилось, повторите проверку")
		return
	}
	_ = json.NewEncoder(w).Encode(guardPlan{guardProfile(req.URI), pin.Interface, pin.IP, network, port})
}

func guardJournalResponse() map[string]any {
	state, record := tunGuardSnapshot()
	data := map[string]any{"state": state}
	if record != nil && record.Active.Policy.Profile != "" {
		data["managed"] = true
		// The receipt and profile remain private. Any replacement or new
		// TUN lease changes this opaque generation before the Polkit check.
		data["generation"] = record.Checksum
	}
	return data
}

// A managed lock permits no bootstrap DNS after activation. Keep the
// original host for TLS/SNI but disable the F10 DNS observer until the
// administrator releases the lock. Never silently repin on network change.
func approvedGuardEndpoint(req ConnectRequest, iface, host string) (*endpointPin, error) {
	ns, err := tunNamespace()
	if err != nil {
		return nil, err
	}
	record, err := readTUNGuard(ns, tunBoot())
	if err != nil {
		return nil, errors.New("TUN guard: проверьте журнал Kill Switch и восстановление")
	}
	return endpointFromGuard(record, req, iface, host)
}

func endpointFromGuard(record *guardRecord, req ConnectRequest, iface, host string) (*endpointPin, error) {
	if record == nil || record.Active.Policy.Profile == "" {
		return nil, nil
	}
	p := record.Active.Policy
	if p.Profile != guardProfile(req.URI) || iface != "" && iface != p.Interface || req.Settings.Mode == "proxy" {
		return nil, errors.New("TUN guard: Kill Switch закреплён за другим сервером, режимом или интерфейсом")
	}
	pin := &endpointPin{Host: host, IP: p.Endpoint, Answers: []netip.Addr{p.Endpoint}, Interface: p.Interface, guardChecksum: record.Checksum}
	req.endpoint = pin
	if !p.matchesRequest(req, p.Interface) {
		return nil, errors.New("TUN guard: параметры транспорта не совпадают с Kill Switch")
	}
	if err := pin.confirmInterface(p.Interface); err != nil {
		return nil, err
	}
	pin.ctx, pin.cancel = context.WithCancel(context.Background())
	return pin, nil
}

type guardStartup struct {
	*os.File
	record *guardRecord
}

// All path components are root-controlled. The installer uses the same
// namespace lock for replacement and removal of this exact script.
func guardHelperTrusted(path string) bool {
	if !filepath.IsAbs(path) || path != filepath.Clean(path) {
		return false
	}
	for name := path; ; name = filepath.Dir(name) {
		var st unix.Stat_t
		if unix.Lstat(name, &st) != nil || st.Uid != 0 || st.Mode&0022 != 0 {
			return false
		}
		if name == path {
			if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Mode&07000 != 0 || st.Mode&0100 == 0 {
				return false
			}
		} else if st.Mode&unix.S_IFMT != unix.S_IFDIR {
			return false
		}
		if name == "/" {
			return true
		}
	}
}

// Called outside s.mu after starting the supervisor but before publishing
// running. A failure rolls back only the connection. The lock remains.
func (g *guardStartup) bind(ctx context.Context) error {
	if g.record == nil || g.record.Active.Policy.Profile == "" {
		return nil
	}
	original := g.record.Active.Policy
	if !guardHelperTrusted(guardHelper) {
		return errors.New("проверьте установку утилиты Kill Switch")
	}
	// Check the actual route/rule plan before granting access to the tunnel.
	selection, err := currentGuardSelection()
	if err != nil {
		return err
	}
	if err = requireGuardTable(ctx, g.record, readGuardReceipt, readTUNGuard); err != nil {
		return err
	}
	op, cancel := context.WithTimeout(ctx, 7*time.Second)
	defer cancel()
	cmd := exec.CommandContext(op, "/usr/bin/python3", "-I", "-S", guardHelper, "bind-managed", "--profile", original.Profile, "--receipt", g.record.Active.Receipt)
	cmd.ExtraFiles = []*os.File{g.File}
	cmd.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C"}
	cmd.WaitDelay = 250 * time.Millisecond
	if err = cmd.Run(); err != nil {
		return errors.New("не удалось разрешить новый туннель. Проверьте Kill Switch и восстановите журнал, если операция была прервана")
	}
	state, next := tunGuardSnapshot()
	if state != "selected" || !confirmedGuardBinding(original, selection, next) {
		return errors.New("Kill Switch не подтвердил новую сессию TUN")
	}
	return requireGuardTable(ctx, next, readGuardReceipt, readTUNGuard)
}

func confirmedGuardBinding(original guardPolicy, expected guardSelection, record *guardRecord) bool {
	if record == nil {
		return false
	}
	next := record.Active.Policy
	if next.Tun == nil || *next.Tun != expected || next.Nonce == original.Nonce {
		return false
	}
	next.Tun, next.Nonce = original.Tun, original.Nonce
	return next == original
}

func currentGuardSelection() (guardSelection, error) {
	var t guardSelection
	j, err := activeTUNJournal()
	if err != nil || j == nil {
		return t, errors.New("Kill Switch: сессия TUN не найдена")
	}
	reader, err := newTUNReader()
	if err != nil {
		return t, err
	}
	defer reader.Close()
	links, err := reader.LinkList()
	if err != nil {
		return t, err
	}
	for _, link := range links {
		if link.Attrs().Name == "velum0" {
			t = guardSelection{Index: link.Attrs().Index, Session: j.Session, Group: j.Mark}
			if t.state(j, links, tunAllObjects, activeTUNJournal) == "selected" {
				return t, nil
			}
			break
		}
	}
	return t, errors.New("Kill Switch: не подтверждены интерфейс и маршруты TUN")
}
