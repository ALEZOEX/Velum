//go:build linux

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"regexp"
	"strings"

	"github.com/sagernet/netlink"
	"golang.org/x/sys/unix"
)

// The administrative helper owns the independent guard and its private journal.
// The TUN supervisor's socket-owned resolver filter is a separate table.
// Keep keys in ASCII order to match velum_guard.py:journal_bytes (v2).
type guardSelection struct {
	Group   uint32 `json:"group"`
	Index   int    `json:"index"`
	Session string `json:"session"`
}

type guardPolicy struct {
	Endpoint  netip.Addr      `json:"endpoint"`
	Index     int             `json:"index"`
	Interface string          `json:"interface"`
	Neighbor  netip.Addr      `json:"neighbor,omitzero"`
	Nonce     string          `json:"nonce"`
	Port      uint16          `json:"port"`
	Profile   string          `json:"profile,omitempty"`
	Protocol  string          `json:"protocol"`
	Source    netip.Addr      `json:"source,omitzero"`
	Tun       *guardSelection `json:"tun"`
}

type guardRecord struct {
	Active struct {
		Policy  guardPolicy `json:"policy"`
		Receipt string      `json:"receipt"`
	} `json:"active"`
	Boot      string `json:"boot"`
	Checksum  string `json:"checksum,omitempty"`
	Namespace string `json:"namespace"`
	Version   int    `json:"version"`
}

var guardInterface = regexp.MustCompile(`^[a-zA-Z][a-zA-Z0-9_.-]{0,14}$`)

func guardHex(value string, length int) bool {
	_, err := hex.DecodeString(value)
	return len(value) == length && err == nil && value == strings.ToLower(value)
}

func guardGlobal6(addr netip.Addr) bool {
	return addr.Zone() == "" && (netip.MustParsePrefix("2000::/3").Contains(addr) ||
		netip.MustParsePrefix("fc00::/7").Contains(addr)) && !netip.MustParsePrefix("fdfe:7665:6c75::/126").Contains(addr)
}

func (p guardPolicy) valid() bool {
	if p.Profile != "" && !guardHex(p.Profile, 64) || !guardInterface.MatchString(p.Interface) || p.Interface == "velum0" || p.Interface == "lo" || p.Index <= 0 || p.Index > 0x7fffffff ||
		!guardHex(p.Nonce, 32) || (p.Protocol != "tcp" && p.Protocol != "udp") {
		return false
	}
	switch p.Port {
	case 0, 53, 67, 68, 853, 5353, 5355:
		return false
	}
	if t := p.Tun; t != nil && (t.Index <= 0 || t.Index > 0x7fffffff || t.Index == p.Index || !guardHex(t.Session, 32) || t.Group < 65536 || t.Group > 0x7fffffff) {
		return false
	}
	if p.Endpoint.Is4() {
		first := p.Endpoint.As4()[0]
		return !p.Source.IsValid() && !p.Neighbor.IsValid() && first > 0 && first < 224 && p.Endpoint.IsGlobalUnicast() &&
			!netip.MustParsePrefix("172.28.0.0/30").Contains(p.Endpoint)
	}
	return p.Port != 546 && p.Port != 547 && guardGlobal6(p.Endpoint) && guardGlobal6(p.Source) &&
		p.Source != p.Endpoint && p.Source != p.Neighbor && p.Neighbor.Zone() == "" &&
		(guardGlobal6(p.Neighbor) || p.Neighbor.IsLinkLocalUnicast() && p.Neighbor.Is6() && !p.Neighbor.Is4In6())
}

func parseTUNGuard(data []byte, namespace, boot string) (*guardRecord, error) {
	var r guardRecord
	if json.Unmarshal(data, &r) != nil || r.Boot != boot || boot == "" || r.Namespace != namespace || r.Version != 2 {
		return nil, errors.New("guard journal unconfirmed, check status, recover or revoke-tun")
	}
	// Exact encoding rejects missing, duplicate and unknown keys, including
	// a pending transaction with a null target (interrupted removal).
	canonical, err := json.Marshal(r)
	if err != nil || !bytes.Equal(canonical, data) || !guardHex(r.Active.Receipt, 64) || !r.Active.Policy.valid() {
		return nil, errors.New("invalid or pending guard selection, check status or recover")
	}
	sum := r.Checksum
	r.Checksum = ""
	body, err := json.Marshal(r)
	if err != nil || sum != fmt.Sprintf("%x", sha256.Sum256(body)) {
		return nil, errors.New("guard journal checksum mismatch")
	}
	r.Checksum = sum
	return &r, nil
}

func readTUNGuard(namespace, boot string) (*guardRecord, error) {
	const dirFlags = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_CLOEXEC | unix.O_NOFOLLOW
	run, err := unix.Open("/run", dirFlags, 0)
	if err != nil {
		return nil, err
	}
	defer unix.Close(run)
	var parent unix.Stat_t
	if unix.Fstat(run, &parent) != nil || parent.Uid != 0 || parent.Mode&0022 != 0 {
		return nil, errors.New("unsafe guard runtime directory")
	}
	dir, err := unix.Openat(run, "velum-guard", dirFlags, 0)
	if errors.Is(err, unix.ENOENT) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer unix.Close(dir)
	var s unix.Stat_t
	if trustedTUNFile(dir, true) != nil || unix.Fstat(dir, &s) != nil || s.Mode&07777 != 0700 || s.Dev != parent.Dev {
		return nil, errors.New("unsafe guard directory")
	}
	fd, err := unix.Openat(dir, "net-"+namespace+".json", unix.O_RDONLY|unix.O_NONBLOCK|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
	if errors.Is(err, unix.ENOENT) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), "guard-journal")
	defer f.Close()
	const limit = 16384
	if trustedTUNFile(fd, false) != nil || unix.Fstat(fd, &s) != nil || s.Mode&07777 != 0600 || s.Dev != parent.Dev || s.Size > limit {
		return nil, errors.New("unsafe guard journal")
	}
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil || int64(len(data)) != s.Size {
		return nil, errors.New("incomplete guard journal")
	}
	return parseTUNGuard(data, namespace, boot)
}

// A manually selected guard still requires a literal server IP. Managed
// sessions additionally bind the exact pre-resolved profile, including SNI.
func (p guardPolicy) matchesRequest(req ConnectRequest, iface string) bool {
	if req.Settings.Mode == "proxy" || req.endpoint == nil || req.endpoint.IP != p.Endpoint || iface != p.Interface {
		return false
	}
	out, err := endpointOutbound(req.URI)
	if err != nil {
		return false
	}
	network, port, ok := guardTransport(out)
	if !ok || port != p.Port || network != p.Protocol {
		return false
	}
	server, _ := out["server"].(string)
	address, err := netip.ParseAddr(server)
	if p.Profile == "" {
		return err == nil && address == p.Endpoint
	}
	return p.Profile == guardProfile(req.URI) && (err != nil || address.Unmap() == p.Endpoint)
}

func (p guardPolicy) matchesRoute(route netlink.Route) bool {
	if route.LinkIndex != p.Index || route.Type != unix.RTN_UNICAST || len(route.MultiPath) > 0 {
		return false
	}
	src, ok := netip.AddrFromSlice(route.Src)
	if !ok || !src.IsGlobalUnicast() {
		return false
	}
	if p.Endpoint.Is4() {
		return src.Unmap().Is4()
	}
	next := p.Endpoint
	if len(route.Gw) > 0 {
		next, ok = netip.AddrFromSlice(route.Gw)
		if !ok {
			return false
		}
	}
	return src == p.Source && next == p.Neighbor
}

func (p guardPolicy) validatePath() error {
	h, err := newTUNReader()
	if err != nil {
		return err
	}
	defer h.Close()
	link, err := h.LinkByIndex(p.Index)
	if err != nil || link.Attrs().Name != p.Interface || link.Attrs().Flags&net.FlagUp == 0 ||
		link.Attrs().RawFlags&unix.IFF_LOWER_UP == 0 {
		return errors.New("изменился сетевой интерфейс защиты")
	}
	routes, err := h.RouteGetWithOptions(p.Endpoint.AsSlice(), &netlink.RouteGetOptions{Oif: p.Interface})
	if err != nil || len(routes) != 1 || !p.matchesRoute(routes[0]) {
		return errors.New("физический маршрут не совпадает с настройками защиты")
	}
	return nil
}

// Validate while the old connection is still usable. Take the CLI namespace
// lock even before the first journal exists. Otherwise enable could run
// between reading an empty slot and acquiring the next TUN lease.
// Neither side waits for a lock. Disconnect never requires this lease.
func prepareTUNGuard(ctx context.Context, req ConnectRequest, iface string, replacing bool) (guardHandover, error) {
	if replacing && req.endpoint != nil {
		if _, err := tunResolverUID(); err != nil {
			return nil, err
		}
	}
	ns, err := tunNamespace()
	if err != nil {
		return nil, err
	}
	lock, err := os.Open("/proc/self/ns/net")
	if err != nil {
		return nil, err
	}
	if err = unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		lock.Close()
		return nil, errors.New("фильтр занят, повторите подключение после завершения настройки")
	}
	r, err := readTUNGuard(ns, tunBoot())
	if err == nil {
		err = validateGuardRequest(ctx, r, req, iface, replacing)
	}
	if err != nil {
		lock.Close()
		return nil, err
	}
	return &guardStartup{File: lock, record: r}, nil
}

func validateGuardRequest(ctx context.Context, r *guardRecord, req ConnectRequest, iface string, replacing bool) error {
	if req.endpoint != nil && req.endpoint.guardChecksum != "" && (r == nil || req.endpoint.guardChecksum != r.Checksum) {
		return errors.New("Kill Switch изменился во время подготовки, повторите подключение")
	}
	if r == nil {
		return nil
	}
	p := r.Active.Policy
	if !p.matchesRequest(req, iface) || p.Profile != "" && req.endpoint.guardChecksum != r.Checksum {
		return errors.New("режим, адрес, порт, транспорт или интерфейс не совпадают с настройками защиты. Для смены сервера отключите VPN и обновите настройки фильтра")
	}
	if err := p.validatePath(); err != nil {
		return err
	}
	if replacing {
		if _, err := tunGuardGroups(r, nil); err != nil {
			return err
		}
	}
	return requireGuardTable(ctx, r, readGuardReceipt, readTUNGuard)
}

func (t guardSelection) matchesLink(links []netlink.Link) bool {
	found := false
	for _, link := range links {
		if link.Attrs().Group != t.Group {
			continue
		}
		tun, ok := link.(*netlink.Tuntap)
		if found || !ok || tun.Index != t.Index || tun.Mode != netlink.TUNTAP_MODE_TUN || !tun.NonPersist ||
			tun.Name != "velum0" || tun.Alias != "velum:"+t.Session || tun.Attrs().Flags&net.FlagUp == 0 {
			return false
		}
		found = true
	}
	return found
}

// Attempt is written before the mutation. Check the same identities used by
// recovery, ignoring unrelated routes and rules in the namespace.
func guardPlanPresent(j *tunJournal, index int, live []tunObject) bool {
	expected := make(map[string]bool, len(j.Objects))
	hasRoute := false
	for _, o := range j.Objects {
		key, err := o.canonical()
		if err != nil || expected[key] {
			return false
		}
		expected[key] = true
		if o.Kind == "route" {
			attrs, err := tunAttrs(o.Wire)
			if err != nil || tunValue(attrs, unix.RTA_OIF) != uint32(index) {
				return false
			}
			hasRoute = true
		}
	}
	// The initial resolver-only plan can be complete before the TUN plan is appended.
	if !hasRoute {
		return false
	}
	for _, o := range live {
		if !o.marked(j.Mark) {
			continue
		}
		key, err := o.canonical()
		if err != nil || !expected[key] {
			return false
		}
		delete(expected, key)
	}
	return len(expected) == 0
}

func (t guardSelection) state(j *tunJournal, links []netlink.Link, dump func() ([]tunObject, error), reread func() (*tunJournal, error)) string {
	state := "stale"
	if j != nil && j.Session == t.Session && j.Mark == t.Group {
		if j.Attempt != len(j.Objects) || j.Attempt == 0 {
			return "unconfirmed"
		}
		if t.matchesLink(links) {
			live, err := dump()
			if err != nil || !guardPlanPresent(j, t.Index, live) {
				return "unconfirmed"
			}
			state = "selected"
		}
	}
	next, err := reread()
	if err != nil && !errors.Is(err, unix.ENOENT) {
		return "unconfirmed"
	}
	if (j == nil) != (next == nil) {
		return "unconfirmed"
	}
	if j != nil && (next.Session != j.Session || next.Mark != j.Mark ||
		next.Hash != j.Hash || next.Attempt != j.Attempt) {
		return "unconfirmed"
	}
	return state
}

// A point-in-time comparison of both journals, link, routes and rules. Do not
// expose paths, addresses or receipts, or claim that OUTPUT is filtering.
func tunGuardJournalState() string {
	state, _ := tunGuardSnapshot()
	return state
}

func tunGuardSnapshot() (string, *guardRecord) {
	const unknown = "unconfirmed"
	ns, err := tunNamespace()
	if err != nil {
		return unknown, nil
	}
	boot := tunBoot()
	record, err := readTUNGuard(ns, boot)
	if err != nil {
		return unknown, nil
	}
	if record == nil {
		return "absent", nil
	}
	t := record.Active.Policy.Tun
	if t == nil {
		return "pinned", record
	}
	j, err := activeTUNJournal()
	if err != nil && !errors.Is(err, unix.ENOENT) {
		return unknown, nil
	}
	h, err := newTUNReader()
	if err != nil {
		return unknown, nil
	}
	defer h.Close()
	links, err := h.LinkList()
	if err != nil {
		return unknown, nil
	}
	state := t.state(j, links, tunAllObjects, activeTUNJournal)
	if state == unknown {
		return unknown, nil
	}
	next, err := readTUNGuard(ns, boot)
	if err != nil || next == nil || next.Checksum != record.Checksum {
		return unknown, nil
	}
	return state, record
}
