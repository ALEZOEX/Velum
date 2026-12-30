package main

import (
	"velum/daemon/profile"
	"velum/daemon/wireguardprofile"

	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"debug/buildinfo"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// profileSource is client metadata, not proof of provider approval.
type profileSource string

func (src profileSource) validate() error {
	if src == "" || src == "local" {
		return nil
	}
	if len(src) == 16 && strings.TrimLeft(string(src), "0123456789abcdef") == "" {
		return nil
	}
	return errors.New("Некорректный источник профиля")
}

func (src *profileSource) UnmarshalJSON(data []byte) error {
	// JSON null would silently decode as an empty string (legacy client).
	var value *string
	if err := json.Unmarshal(data, &value); err != nil || value == nil {
		return errors.New("Некорректный источник профиля")
	}
	*src = profileSource(*value)
	return src.validate()
}

type processGuardRequirement bool

func (required *processGuardRequirement) UnmarshalJSON(data []byte) error {
	// A repeated field must never downgrade a requirement. A plain bool
	// would also silently accept null as an omitted capability check.
	if *required || (string(data) != "true" && string(data) != "false") {
		return errors.New("Некорректное требование защиты процессов")
	}
	*required = string(data) == "true"
	return nil
}

// A distinct field also makes older strict JSON decoders reject a v2
// connect if the daemon changed after the client's status check.
type udpLeaseVersion uint8

const linuxTunUDPLeaseVersion udpLeaseVersion = 2

func (version *udpLeaseVersion) UnmarshalJSON(data []byte) error {
	if *version != 0 || string(data) != "2" {
		return errors.New("Некорректная версия защиты UDP")
	}
	*version = linuxTunUDPLeaseVersion
	return nil
}

type windowsOwnerVersion uint8

const windowsTunOwnerVersion windowsOwnerVersion = 2

func (version *windowsOwnerVersion) UnmarshalJSON(data []byte) error {
	if *version != 0 || string(data) != "2" {
		return errors.New("Некорректная версия защиты процессов Windows TUN")
	}
	*version = windowsTunOwnerVersion
	return nil
}

type ConnectRequest struct {
	resolvedServer           netip.Addr
	endpoint                 *endpointPin
	operationContext         context.Context
	operationEpoch           uint64
	URI                      string                  `json:"uri"`
	ProfileSource            profileSource           `json:"profileSource,omitempty"`
	Exclusions               []string                `json:"exclusions,omitempty"`
	Settings                 ConnectionSettings      `json:"settings,omitempty"`
	RequireProcessRouteGuard processGuardRequirement `json:"requireProcessRouteGuard,omitempty"`
	RequireLinuxTunUDPLease  processGuardRequirement `json:"requireLinuxTunUdpLease,omitempty"`

	RequireWindowsTunOwnerVersion  windowsOwnerVersion `json:"requireWindowsTunOwnerVersion,omitempty"`
	RequireLinuxTunUDPLeaseVersion udpLeaseVersion     `json:"requireLinuxTunUdpLeaseVersion,omitempty"`
}

// ruleDigest identifies the ordered client rules for status reconciliation.
// It is neither an authorization token nor a digest of generated core rules.
func (req ConnectRequest) ruleDigest() string {
	if req.ProfileSource == "" || req.ProfileSource == "local" || req.Settings.RouteMode != "rules" || len(req.Exclusions) != 0 {
		return ""
	}
	fields := make([]string, 0, 2+3*len(req.Settings.Rules))
	fields = append(fields, "velum-rules-v1", req.Settings.GeoRevision)
	for _, rule := range req.Settings.Rules {
		fields = append(fields, rule.Action, rule.Type, rule.Value)
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(fields); err != nil {
		return ""
	}
	sum := sha256.Sum256(bytes.TrimSuffix(buf.Bytes(), []byte{'\n'}))
	return hex.EncodeToString(sum[:])
}

type guardHandover interface {
	io.Closer
	bind(context.Context) error
}

type service struct {
	geoDir                                               string
	lifecycleOnce                                        sync.Once
	lifecycle                                            chan struct{}
	shutdownComplete                                     bool
	controlGeneration                                    uint64
	checkGeneration                                      uint64
	controlCancel                                        context.CancelFunc
	starting                                             bool
	closing                                              bool
	statusOnce                                           sync.Once
	statusCache                                          atomic.Pointer[statusSnapshot]
	endpoint                                             *endpointPin
	endpointLookup                                       endpointLookupFunc
	mu                                                   sync.Mutex
	cmd                                                  *exec.Cmd
	xrayCmd                                              *exec.Cmd
	xrayDone                                             chan struct{}
	xray                                                 string
	done                                                 chan struct{}
	state, lastError, core, interfaceName, dir, token    string
	tun                                                  bool
	windowsProcessOwner                                  bool
	linuxTunUDPLease                                     bool
	linuxOwnerUID                                        uint32
	tunActive                                            bool
	tunManaged                                           bool
	tunLife                                              io.Closer
	tunCleanupErr                                        error
	proxyPort                                            int
	connectedAt                                          time.Time
	verified                                             bool
	verifiedAt                                           time.Time
	latencyMs                                            *int64
	activeProfile, activeSource, activeRuleDigest        string
	desired                                              *ConnectRequest
	reconnectAt                                          time.Time
	reconnectAttempts                                    int
	apiAddress, apiSecret                                string
	serviceMode, activeInterface                         string
	uploadTotal, downloadTotal, uploadRate, downloadRate *int64
	sampleAt                                             time.Time
	logs                                                 logBuffer

	// Defaults to platform recovery + preflight; injectable for tests.
	tunPreflight   func(map[string]any) error
	waitForStartup func(context.Context, <-chan struct{}, <-chan struct{}) error
}

// Only the lifecycle owner can stop processes. Publish the transition before
// waiting, and keep any handles necessary to retry an incomplete cleanup.
func (s *service) stopCore() error {
	s.mu.Lock()
	if s.endpoint != nil {
		s.endpoint.cancel()
		s.endpoint = nil
	}
	cmd, done, life := s.cmd, s.done, s.tunLife
	xray, xrayDone := s.xrayCmd, s.xrayDone
	managed := s.tunManaged
	transition := s.state
	if transition != "connecting" {
		s.state = "disconnecting"
	}
	s.verified = false
	s.latencyMs = nil
	s.apiAddress, s.apiSecret = "", ""
	s.publishStatusLocked()
	s.mu.Unlock()

	if life != nil {
		// A pending Xray still needs the routes owned by the guardian.
		if err := stopProcess(xray, xrayDone); err != nil {
			return s.incompleteStop(err)
		}
		xray, xrayDone = nil, nil
		_ = life.Close()
		life = nil
	}
	processErr := stopProcess(cmd, done)
	xrayErr := stopProcess(xray, xrayDone)
	var recoveryErr error
	if processErr == nil && xrayErr == nil && managed {
		recoveryErr = recoverTUN()
	}
	if xrayErr == nil && s.dir != "" {
		_ = os.Remove(filepath.Join(s.dir, "xray.json"))
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	s.tunLife = life
	if processErr == nil {
		s.cmd, s.done = nil, nil
	}
	if xrayErr == nil {
		s.xrayCmd, s.xrayDone = nil, nil
	}
	s.tunCleanupErr = errors.Join(processErr, xrayErr, recoveryErr)
	if s.tunCleanupErr == nil {
		s.tunManaged, s.tunActive = false, false
		s.state = "disconnected"
		if transition == "connecting" {
			s.state = transition
		}
	} else {
		s.state = "error"
		s.lastError = s.tunCleanupErr.Error()
	}
	s.connectedAt = time.Time{}
	s.activeInterface, s.activeProfile, s.activeSource = "", "", ""
	s.activeRuleDigest = ""
	s.publishStatusLocked()
	return s.tunCleanupErr
}

func (s *service) incompleteStop(err error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.tunCleanupErr = err
	s.state, s.lastError = "error", err.Error()
	s.publishStatusLocked()
	return err
}

func (s *service) stop() error {
	s.mu.Lock()
	s.desired = nil
	s.reconnectAt = time.Time{}
	s.reconnectAttempts = 0
	s.state = "disconnecting"
	s.publishStatusLocked()
	s.mu.Unlock()
	if err := s.stopCore(); err != nil {
		return err
	}
	// The lifecycle is still held and both child Wait calls have drained
	// their log writers. Release the old URI and key copies on disconnect.
	s.logs.setSecrets(nil)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lastError = ""
	s.logs.add("info", "Соединение остановлено")
	s.publishStatusLocked()
	return nil
}
func (s *service) connect(uri string, exclusions ...string) error {
	return s.connectRequest(ConnectRequest{URI: uri, Exclusions: exclusions})
}

func (s *service) processRouteGuard(goos string) bool {
	return s.tun && (goos == "linux" || goos == "windows" && s.windowsProcessOwner)
}

// Build metadata distinguishes the patched core from older builds of the
// same version. The executable must already be trusted by the installer.
func hasLinuxTunUDPLease(info *buildinfo.BuildInfo) bool {
	return hasSingReplacement(info, "./velum-sing-udp2") || hasLinuxOwnerClient(info)
}

func hasLinuxOwnerClient(info *buildinfo.BuildInfo) bool {
	return hasSingReplacement(info, "./velum-sing-udp2-owner1")
}

func hasSingReplacement(info *buildinfo.BuildInfo, replacement string) bool {
	if info == nil || info.Path != "github.com/sagernet/sing-box/cmd/sing-box" {
		return false
	}
	for _, dep := range info.Deps {
		if dep.Path == "github.com/sagernet/sing" {
			return dep.Version == "v0.7.13" && dep.Replace != nil &&
				dep.Replace.Path == replacement && dep.Replace.Version == "(devel)"
		}
	}
	return false
}

func (s *service) supportsLinuxTunUDPLease() bool {
	return runtime.GOOS == "linux" && s.tun && s.linuxTunUDPLease &&
		(s.serviceMode != "systemd" || s.linuxOwnerUID != 0)
}

func (s *service) windowsTunOwnerVersion(goos string) windowsOwnerVersion {
	if goos == "windows" && s.processRouteGuard(goos) {
		return windowsTunOwnerVersion
	}
	return 0
}

func hasProcessRules(req ConnectRequest) bool {
	return req.Settings.RouteMode == "rules" &&
		slices.ContainsFunc(req.Settings.Rules, func(r RouteRule) bool { return r.Type == "process" })
}

func (s *service) validateProcessRouteGuard(req ConnectRequest) error {
	if err := s.validateSelectedProcessGuard(req); err != nil {
		return err
	}
	processRules := hasProcessRules(req)
	windowsTun := runtime.GOOS == "windows" && (req.Settings.Mode == "tun" || req.Settings.Mode == "" && s.tun)
	required := req.RequireWindowsTunOwnerVersion
	if required == 0 && windowsTun && processRules {
		// Older clients can send process rules without a version requirement.
		required = windowsTunOwnerVersion
	}
	if required != 0 && (!windowsTun || s.windowsTunOwnerVersion(runtime.GOOS) != required) {
		return errors.New("Для правил процессов в Windows TUN обновите службу Velum и ядро sing-box")
	}
	linuxTun := managedEndpoint(s.tun, req)
	if linuxTun && processRules && s.serviceMode == "systemd" && s.linuxOwnerUID == 0 {
		return errors.New("Для маршрутизации приложений обновите службу Velum и ядро Linux. Служба не может определить владельца соединения")
	}
	if linuxTun && s.supportsLinuxTunUDPLease() {
		return nil
	}
	// Older clients omit the requirement even when routing by process.
	if bool(req.RequireLinuxTunUDPLease) || req.RequireLinuxTunUDPLeaseVersion != 0 || (linuxTun && processRules) {
		return errors.New("Для правил процессов в Linux TUN нужна защита UDP. Обновите службу Velum и ядро sing-box")
	}
	return nil
}

// Match effectiveSourceRouting's selected-app scope before admitting a
// replacement. The profile compiler still validates all individual rules.
func (s *service) validateSelectedProcessGuard(req ConnectRequest) error {
	if !req.RequireProcessRouteGuard {
		return nil
	}
	if !s.processRouteGuard(runtime.GOOS) || (req.Settings.Mode != "" && req.Settings.Mode != "tun") {
		return errors.New("Для режима «Выбранные» нужен TUN с защитой от неизвестных процессов")
	}
	invalid := errors.New("Проверьте правила подписки для режима «Выбранные»")
	rules := req.Settings.Rules
	n := len(rules)
	if req.ProfileSource == "" || req.ProfileSource == "local" || req.ProfileSource.validate() != nil ||
		req.Settings.RouteMode != "rules" || len(req.Exclusions) != 0 || n < 3 ||
		rules[n-2] != (RouteRule{Type: "protocol", Value: "tcp", Action: "direct"}) ||
		rules[n-1] != (RouteRule{Type: "protocol", Value: "udp", Action: "direct"}) {
		return invalid
	}
	selected := false
	for _, rule := range rules[:n-2] {
		if !selected && rule.Action == "block" && strings.TrimSpace(rule.Value) != "" {
			switch rule.Type {
			case "domain", "domainExact", "ip", "cidr", "geoip", "geosite":
				continue
			}
		}
		if rule.Type != "process" || rule.Action != "proxy" || !selectedProcess(rule.Value, runtime.GOOS) {
			return invalid
		}
		selected = true
	}
	if !selected {
		return invalid
	}
	return nil
}

func selectedProcess(value, goos string) bool {
	if strings.TrimSpace(value) != value || strings.ContainsAny(value, "\x00\r\n") {
		return false
	}
	if goos == "windows" {
		return len(value) > 4 && strings.EqualFold(filepath.Ext(value), ".exe") &&
			!strings.ContainsAny(value, `/\:*?"<>|`)
	}
	// Match the Linux picker and stored app policy. A path such as
	// /proc/self/exe cannot identify the selected executable across processes.
	root, _, _ := strings.Cut(strings.TrimPrefix(value, "/"), "/")
	switch root {
	case "proc", "dev", "sys":
		return false
	}
	return filepath.IsAbs(value) && value != "/" && filepath.Clean(value) == value && !strings.Contains(value, `\`)
}

func (s *service) connectRequest(req ConnectRequest) (result error) {
	if err := s.validateProcessRouteGuard(req); err != nil {
		return err
	}
	if err := req.ProfileSource.validate(); err != nil {
		return err
	}
	if err := req.Settings.Validate(s.tun); err != nil {
		return err
	}
	ruleDigest := req.ruleDigest()
	tun := s.tun
	if req.Settings.Mode != "" {
		tun = req.Settings.Mode == "tun"
	}
	if managedEndpoint(s.tun, req) && req.endpoint == nil {
		out, e := endpointOutbound(req.URI)
		if e != nil {
			return e
		}
		ip, e := netip.ParseAddr(out["server"].(string))
		if e != nil {
			return errors.New("Linux TUN endpoint requires preparation outside lifecycle lock")
		}
		if _, e = safeEndpointIPs([]netip.Addr{ip}); e != nil {
			return e
		}
		pinCtx, cancel := context.WithCancel(context.Background())
		req.endpoint = &endpointPin{Host: ip.String(), IP: ip, Answers: []netip.Addr{ip}, ctx: pinCtx, cancel: cancel}
		defer func() {
			if result != nil {
				cancel()
			}
		}()
		req.resolvedServer = ip
	}
	opCtx := req.operationContext
	if opCtx == nil {
		opCtx = context.Background()
	}
	// The status endpoint never waits for socket activation. Check the
	// helper and its installed UID before tearing down the previous session.
	if tun && s.serviceMode == "systemd" && hasProcessRules(req) {
		if err := checkLinuxOwner(opCtx, s.linuxOwnerUID); err != nil {
			return err
		}
	}
	if err := req.Settings.LoadGeo(opCtx, s.geoDir); err != nil {
		return err
	}
	var cfg, companionConfig map[string]any
	var err error
	proxyPort := req.Settings.ProxyPort
	if proxyPort == 0 {
		proxyPort = 2080
	}
	var bridgePort *localPort
	activeInterface := s.interfaceName
	if req.Settings.Interface != "" {
		activeInterface = req.Settings.Interface
	}
	if req.endpoint != nil && req.endpoint.Interface != "" {
		activeInterface = req.endpoint.Interface
	}
	wireguard := strings.HasPrefix(req.URI, wireguardprofile.Scheme)
	if wireguard {
		cfg, err = wireguardprofile.BuildDesktopConfig(req.URI, tun, activeInterface, req.Settings, req.Exclusions)
	} else if profile.IsXHTTP(req.URI) {
		if s.xray == "" {
			return errors.New("Для XHTTP необходимо установить Xray и запустить службу с --xray /полный/путь/xray")
		}
		if req.Settings.Fragment {
			return errors.New("Для XHTTP отключите TLS-фрагментацию: она пока доступна только в sing-box")
		}
		iface := activeInterface
		if tun && iface == "" {
			parsed, parseErr := profile.ParseXHTTP(req.URI)
			if parseErr != nil {
				return parseErr
			}
			targetHost := parsed.Server
			if req.resolvedServer.IsValid() {
				targetHost = req.resolvedServer.String()
			}
			detected, detErr := detectOutboundInterface(targetHost)
			if detErr == nil && detected != "" {
				iface = detected
			} else {
				return errors.New("Для XHTTP в TUN не удалось автоматически определить физический интерфейс; укажите его в настройках")
			}
		}
		bridgePort, err = reserveLocalPort(proxyPort, true)
		if err != nil {
			return errors.New("Не удалось выделить локальный порт Xray")
		}
		defer bridgePort.release()
		bridgeAddress := bridgePort.address
		password, e := profile.NewBridgePassword()
		if e != nil {
			return e
		}
		if req.resolvedServer.IsValid() {
			companionConfig, err = xrayConfigPinned(req.URI, bridgeAddress, password, iface, req.resolvedServer)
		} else {
			companionConfig, err = xrayConfig(req.URI, bridgeAddress, password, iface)
		}
		if err != nil {
			return err
		}
		activeInterface = iface
		bridge, e := bridgeOutbound(bridgeAddress, password)
		if e != nil {
			return e
		}
		cfg, err = profile.BuildConfigWithOutbound(bridge, tun, s.interfaceName, req.Settings)
	} else {
		if req.resolvedServer.IsValid() || req.endpoint != nil {
			out, e := profile.Outbound(req.URI)
			if e != nil {
				return e
			}
			ip := req.resolvedServer
			if !ip.IsValid() {
				ip = req.endpoint.IP
			}
			pinOutboundServer(out, ip)
			cfg, err = profile.BuildConfigWithOutbound(out, tun, activeInterface, req.Settings)
		} else {
			cfg, err = profile.BuildConfig(req.URI, tun, s.interfaceName, req.Settings)
		}
	}
	if err != nil {
		return err
	}
	if !wireguard {
		if err = profile.ApplyExclusions(cfg, req.Exclusions); err != nil {
			return err
		}
		profile.ProtectMixedNames(cfg)
	}
	if tun {
		remote := companionServer(companionConfig)
		if remote == "" {
			remote = primaryServer(cfg)
		}
		if runtime.GOOS == "windows" {
			if err = validateWindowsTUNEndpoint(remote, activeInterface, net.InterfaceByName); err != nil {
				return err
			}
		}
		if err = excludeTunServer(cfg, remote); err != nil {
			return err
		}
	}
	apiPort, err := reserveLocalPort(proxyPort, false)
	if err != nil {
		return errors.New("Не удалось выделить порт статистики")
	}
	defer apiPort.release()
	address := apiPort.address
	random := make([]byte, 32)
	if _, err = rand.Read(random); err != nil {
		return err
	}
	secret := hex.EncodeToString(random)
	cfg["experimental"] = map[string]any{"clash_api": map[string]any{"external_controller": address, "secret": secret, "access_control_allow_origin": []string{"http://localhost.invalid"}}}
	if tun && runtime.GOOS == "linux" && activeInterface != "" {
		route := cfg["route"].(map[string]any)
		route["default_interface"], route["auto_detect_interface"] = activeInterface, false
	}
	data, err := json.Marshal(cfg)
	if err != nil {
		return err
	}
	path := filepath.Join(s.dir, "config.json")
	// A candidate is checked before replacing an existing connection.
	candidate := filepath.Join(s.dir, "candidate.json")
	defer os.Remove(candidate)
	if err = os.WriteFile(candidate, data, 0600); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(opCtx, 8*time.Second)
	defer cancel()
	check := exec.CommandContext(ctx, s.core, "check", "-c", candidate)
	check.WaitDelay = time.Second
	if err = check.Run(); err != nil {
		return errors.New("sing-box отклонил конфигурацию; проверьте протокол, параметры и сборку ядра")
	}
	xrayCandidate := filepath.Join(s.dir, "candidate-xray.json")
	if companionConfig != nil {
		defer os.Remove(xrayCandidate)
		if err = writeCheckedXrayContext(opCtx, s.xray, xrayCandidate, companionConfig); err != nil {
			return err
		}
	}
	checkTUN := s.tunPreflight
	if checkTUN == nil {
		checkTUN = checkTUNResources
	}
	// Reject conflicts before stopping a proxy-only connection. An existing
	// owned TUN must first close so its resources are no longer in the dump.
	if tun && (s.cmd == nil || !s.tunActive) {
		if err = checkTUN(cfg); err != nil {
			return err
		}
	}
	// The lifecycle owner keeps both pins stable without holding the status
	// mutex during the route lookup. Leave the old TUN intact on failure.
	if tun && s.cmd != nil && req.endpoint != nil {
		if err = req.endpoint.confirmInterface(activeInterface); err != nil {
			return err
		}
		if s.tunActive && s.endpoint != nil {
			appIPv6 := s.desired == nil || s.desired.Settings.IPv6 == nil || *s.desired.Settings.IPv6
			err = checkTUNReplacement(s.endpoint.IP, req.endpoint.IP, activeInterface, appIPv6)
		} else {
			// A proxy-only session has no TUN policy to mask the new route.
			err = validateEndpointPhysicalRoute(req.endpoint.IP, activeInterface)
		}
		if err != nil {
			return err
		}
	}
	var guard guardHandover
	// A service switching to proxy mode must not report a usable proxy
	// underneath a TUN-only lock, including while no core is running.
	if tun || s.tunActive || s.killSwitchVersion() != 0 {
		var guardErr error
		guard, guardErr = prepareTUNGuard(opCtx, req, activeInterface, s.cmd != nil)
		if guardErr != nil {
			return fmt.Errorf("TUN guard: %w", guardErr)
		}
		if guard != nil {
			defer guard.Close()
		}
	}
	if err := opCtx.Err(); err != nil {
		return err
	}
	if err = s.stopCore(); err != nil {
		return err
	}
	if err = opCtx.Err(); err != nil {
		return err
	}
	// Recheck after teardown and immediately before any new child starts.
	// Only a validated journal permits recovery; preflight refuses unowned resources.
	if tun {
		if err = checkTUN(cfg); err != nil {
			return err
		}
	}
	if err = os.Rename(candidate, path); err != nil {
		return err
	}
	if wireguard {
		// After the core API is ready no component needs another read.
		// Reconnect builds a new candidate from the in-memory request.
		defer os.Remove(path)
	}
	cmd := exec.Command(s.core, "run", "-c", path)
	secrets := collectSecrets(cfg, req.URI, secret)
	if companionConfig != nil {
		secrets = append(secrets, collectSecrets(companionConfig, req.URI, secret)...)
	}
	s.logs.setSecrets(secrets)
	success := false
	defer func() {
		if !success {
			result = errors.Join(result, s.stopCore())
		}
	}()
	managedTUN := tun && runtime.GOOS == "linux"
	startXray := func() error {
		if err := opCtx.Err(); err != nil {
			return err
		}
		xrayPath := filepath.Join(s.dir, "xray.json")
		if err := os.Rename(xrayCandidate, xrayPath); err != nil {
			return err
		}
		if err := bridgePort.release(); err != nil {
			return err
		}
		child, exited, startErr := startXrayContext(opCtx, s.xray, xrayPath, bridgePort.address, &s.logs, checkBridge)
		s.mu.Lock()
		s.xrayCmd, s.xrayDone = child, exited
		s.mu.Unlock()
		return startErr
	}
	if companionConfig != nil && !managedTUN {
		if err = startXray(); err != nil {
			return err
		}
	}
	if err = apiPort.release(); err != nil {
		return err
	}
	var done chan struct{}
	if managedTUN {
		var life io.Closer
		s.mu.Lock()
		s.tunManaged = true
		s.mu.Unlock()
		cmd, done, life, activeInterface, err = startManagedTUNContext(opCtx, s.core, path, &s.logs)
		s.mu.Lock()
		s.cmd, s.done, s.tunLife = cmd, done, life
		s.mu.Unlock()
		if err != nil {
			return err
		}
	} else {
		cmd.Stdout = &s.logs
		cmd.Stderr = &s.logs
		cmd.WaitDelay = time.Second
		configureChild(cmd)
		if err = cmd.Start(); err != nil {
			return errors.New("Не удалось запустить sing-box")
		}
		done = make(chan struct{})
		s.mu.Lock()
		s.cmd, s.done = cmd, done
		s.tunActive = tun
		s.mu.Unlock()
		go func() { _ = cmd.Wait(); close(done) }()
	}
	if managedTUN && companionConfig != nil {
		// A ready guardian has verified the physical route and installed F2 rules.
		if err = startXray(); err != nil {
			return err
		}
	}
	if s.waitForStartup != nil {
		err = s.waitForStartup(opCtx, done, s.xrayDone)
	} else if !managedTUN {
		// Linux's guardian has already checked the API. For direct child
		// starts, a live PID alone does not prove the listener is ready.
		err = awaitCoreAPI(opCtx, address, secret, done, s.xrayDone)
	}
	if err != nil {
		return err
	}
	if req.endpoint != nil {
		// The guardian's original probe ran before installing routes and
		// starting the core. Recheck the actual bound path before publishing
		// running, while a failed start still rolls back the owned TUN.
		if err = req.endpoint.confirmInterface(activeInterface); err != nil {
			return err
		}
		if err = validateEndpointPhysicalRoute(req.endpoint.IP, activeInterface); err != nil {
			return err
		}
	}
	if managedTUN && guard != nil {
		if err = guard.bind(opCtx); err != nil {
			return fmt.Errorf("TUN guard: %w", err)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if opCtx.Err() != nil || req.operationEpoch != 0 && !s.controlCurrentLocked(req.operationEpoch) {
		return context.Canceled
	}
	if failure := s.deadCoreLocked(); failure != "" {
		return errors.New(failure)
	}
	s.state = "running"
	s.lastError = ""
	s.tunActive = tun
	s.activeInterface = activeInterface
	s.connectedAt = time.Now().UTC()
	s.apiAddress = address
	s.apiSecret = secret
	s.proxyPort = proxyPort
	digest := sha256.Sum256([]byte(req.URI))
	s.activeProfile = hex.EncodeToString(digest[:8])
	s.activeSource = string(req.ProfileSource)
	s.activeRuleDigest = ruleDigest
	s.starting = false
	s.endpoint = req.endpoint
	req.endpoint = nil
	req.operationContext = nil
	req.operationEpoch = 0
	req.resolvedServer = netip.Addr{}
	s.desired = &req
	s.reconnectAt = time.Time{}
	s.reconnectAttempts = 0
	s.sampleAt = time.Time{}
	s.uploadTotal = nil
	s.downloadTotal = nil
	s.uploadRate = nil
	s.downloadRate = nil
	success = true
	s.logs.add("info", "Сетевое ядро запущено")
	s.publishStatusLocked()
	return nil
}

func awaitCoreAPI(parent context.Context, address, secret string, coreDone, companionDone <-chan struct{}) error {
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	client := &http.Client{Timeout: time.Second, Transport: &http.Transport{Proxy: nil}}
	defer client.CloseIdleConnections()
	ticker := time.NewTicker(20 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-coreDone:
			return errors.New("Ядро завершилось при запуске")
		case <-companionDone:
			return errors.New("Xray завершился при запуске")
		case <-ctx.Done():
			return fmt.Errorf("API ядра не готов: %w", ctx.Err())
		case <-ticker.C:
			req, err := http.NewRequestWithContext(ctx, "GET", "http://"+address+"/configs", nil)
			if err != nil {
				return err
			}
			req.Header.Set("Authorization", "Bearer "+secret)
			res, err := client.Do(req)
			if err == nil {
				res.Body.Close()
				if res.StatusCode == http.StatusOK {
					return nil
				}
			}
		}
	}
}

func decodeBody(w http.ResponseWriter, r *http.Request, target any) error {
	limit := int64(128 << 10)
	if _, ok := target.(*ConnectRequest); ok {
		// Reserve the desktop route profile import budget in addition to
		// the URI and settings. Up to 500 rules can carry 1024 bytes each.
		limit += 1 << 20
	}
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit))
	d.DisallowUnknownFields()
	if err := d.Decode(target); err != nil {
		return errors.New("Некорректное тело запроса")
	}
	var extra any
	if d.Decode(&extra) != io.EOF {
		return errors.New("Лишние данные запроса")
	}
	return nil
}
func coreRequest(parent context.Context, address, secret, path string, target any) error {
	if address == "" {
		return errors.New("API ядра недоступен")
	}
	timeout := 10 * time.Second
	if path == "/connections" {
		timeout = 1500 * time.Millisecond
	}
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "GET", "http://"+address+path, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+secret)
	client := http.Client{
		Transport: &http.Transport{Proxy: nil, ResponseHeaderTimeout: 9 * time.Second},
		Timeout:   10 * time.Second,
		// The authenticated core API must never redirect us to a direct URL.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	defer client.CloseIdleConnections()
	response, err := client.Do(req)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != 200 {
		return errors.New("Ядро не подтвердило доступность сервера")
	}
	// A valid JSON prefix alone must not confirm a successful measurement.
	body := &io.LimitedReader{R: response.Body, N: (4 << 20) + 1}
	decoder := json.NewDecoder(body)
	if err := decoder.Decode(target); err != nil {
		return err
	}
	var extra json.RawMessage
	if decoder.Decode(&extra) != io.EOF || body.N == 0 {
		return errors.New("Некорректный ответ API ядра")
	}
	return nil
}
func (s *service) refreshStats() { s.refreshStatsContext(context.Background()) }
func (s *service) refreshStatsContext(ctx context.Context) {
	s.mu.Lock()
	if s.state != "running" || s.apiAddress == "" {
		s.mu.Unlock()
		return
	}
	address, secret := s.apiAddress, s.apiSecret
	s.mu.Unlock()
	var values struct {
		Upload   int64 `json:"uploadTotal"`
		Download int64 `json:"downloadTotal"`
	}
	if coreRequest(ctx, address, secret, "/connections", &values) != nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.state != "running" || s.apiSecret != secret || s.deadCoreLocked() != "" {
		return
	}
	now := time.Now()
	up, down := int64(0), int64(0)
	if !s.sampleAt.IsZero() && s.uploadTotal != nil && s.downloadTotal != nil {
		seconds := now.Sub(s.sampleAt).Seconds()
		if seconds > 0 {
			up = int64(float64(max(int64(0), values.Upload-*s.uploadTotal)) / seconds)
			down = int64(float64(max(int64(0), values.Download-*s.downloadTotal)) / seconds)
		}
	}
	s.uploadTotal = &values.Upload
	s.downloadTotal = &values.Download
	s.uploadRate = &up
	s.downloadRate = &down
	s.sampleAt = now
	s.publishStatusLocked()
}

// A manual HTTPS check is a sample, not a continuous liveness signal.
const verificationTTL = time.Minute

func verificationFresh(at time.Time) bool {
	// Include time asleep even on systems whose monotonic clock pauses.
	now := time.Now()
	age := now.UTC().Sub(at)
	return age >= 0 && age < verificationTTL && now.Sub(at) < verificationTTL
}

func (s *service) check() error {
	_, err := s.checkContext(context.Background())
	return err
}
func (s *service) checkContext(ctx context.Context) ([]byte, error) {
	s.mu.Lock()
	if s.state != "running" {
		s.mu.Unlock()
		return nil, errors.New("Сначала подключите сервер")
	}
	if s.closing || s.controlCancel != nil || ctx.Err() != nil {
		s.mu.Unlock()
		return nil, context.Canceled
	}
	if failure := s.deadCoreLocked(); failure != "" {
		s.publishStatusLocked()
		s.mu.Unlock()
		return nil, errors.New(failure)
	}
	pin := s.endpoint
	var healthEpoch uint64
	if pin != nil {
		if pin.NeedsReconnect {
			err := errors.New(pin.Message)
			s.mu.Unlock()
			return nil, err
		}
		healthEpoch = pin.healthEpoch
	}
	// A later check supersedes this one even when it fails on the same core.
	s.checkGeneration++
	generation, control := s.checkGeneration, s.controlGeneration
	s.verified = false
	s.latencyMs = nil
	address, secret := s.apiAddress, s.apiSecret
	done, companionDone := s.done, s.xrayDone
	s.publishStatusLocked()
	s.mu.Unlock()

	checkCtx, cancel := context.WithCancel(ctx)
	watchDone := make(chan struct{})
	go func() {
		defer close(watchDone)
		select {
		case <-done:
			cancel()
		case <-companionDone:
			cancel()
		case <-checkCtx.Done():
		}
	}()
	defer func() { cancel(); <-watchDone }()
	var result struct {
		Delay *int64 `json:"delay"`
	}
	err := coreRequest(checkCtx, address, secret, "/proxies/proxy/delay?timeout=8000&url="+url.QueryEscape("https://example.com"), &result)
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.controlCurrentLocked(control) || s.checkGeneration != generation || ctx.Err() != nil ||
		s.state != "running" || s.apiSecret != secret || s.apiAddress != address ||
		s.endpoint != pin || pin != nil && pin.healthEpoch != healthEpoch {
		return nil, context.Canceled
	}
	if failure := s.deadCoreLocked(); failure != "" {
		s.verified, s.latencyMs = false, nil
		s.publishStatusLocked()
		return nil, errors.New(failure)
	}
	if err != nil || result.Delay == nil || *result.Delay < 0 {
		s.lastError = "Проверка HTTPS через выбранный сервер не прошла"
		s.logs.add("error", s.lastError)
		s.publishStatusLocked()
		return nil, errors.New(s.lastError)
	}
	s.verified = true
	s.verifiedAt = time.Now()
	s.latencyMs = result.Delay
	s.lastError = ""
	s.logs.add("info", "HTTPS через выбранный сервер проверен")
	// Capture the checked session before releasing the lock to a replacement.
	s.publishStatusLocked()
	return s.cachedStatus(), nil
}
func (s *service) deadCoreLocked() string {
	if s.xrayCmd != nil {
		select {
		case <-s.xrayDone:
			return "Ядро Xray неожиданно завершилось"
		default:
		}
	}
	if s.cmd != nil {
		select {
		case <-s.done:
			return "Сетевое ядро неожиданно завершилось"
		default:
		}
	}
	return ""
}

func (s *service) inspectProcess() {
	s.inspectSession(false)
}

// A monitor tick never waits for a foreground lifecycle operation. The
// identity check after interface lookup prevents a stale tick from stopping a
// replacement session.
func (s *service) inspectSession(checkInterface bool) {
	s.mu.Lock()
	cmd, epoch := s.cmd, s.controlGeneration
	iface := ""
	windowsTUN := runtime.GOOS == "windows" && s.tunActive
	if checkInterface && s.state == "running" && s.endpoint == nil {
		iface = s.activeInterface
	}
	s.mu.Unlock()
	var missingInterface bool
	if iface != "" {
		adapter, err := net.InterfaceByName(iface)
		missingInterface = err != nil || windowsTUN && !windowsTUNUplinkReady(adapter)
	}
	if !s.tryLifecycle() {
		return
	}
	defer s.leaveLifecycle()
	s.mu.Lock()
	if !s.controlCurrentLocked(epoch) || s.cmd != cmd {
		s.mu.Unlock()
		return
	}
	message := s.deadCoreLocked()
	if message == "" && missingInterface && s.state == "running" {
		message = fmt.Sprintf("Исходящий интерфейс %s больше не доступен", iface)
	}
	if message == "" {
		s.mu.Unlock()
		return
	}
	controlPending := s.controlCancel != nil
	s.state, s.lastError = "error", message
	s.verified = false
	s.publishStatusLocked()
	s.mu.Unlock()
	if err := s.stopCore(); err != nil {
		message = errors.Join(errors.New(message), err).Error()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.logs.add("error", message)
	// A command preparing a replacement may have started before this
	// tick or during stopCore. Its result and retry policy take priority.
	if controlPending || !s.controlCurrentLocked(epoch) {
		return
	}
	s.state, s.lastError = "error", message
	s.scheduleReconnectLocked(2 * time.Second)
	s.publishStatusLocked()
}

func (s *service) monitor(ctx context.Context) {
	s.ensureStatusCache()
	observerCtx, stopObserver := context.WithCancel(ctx)
	observerDone := make(chan struct{})
	go func() {
		defer close(observerDone)
		timer := time.NewTicker(time.Second)
		defer timer.Stop()
		for {
			select {
			case <-observerCtx.Done():
				return
			case <-timer.C:
				s.observeEndpoint(observerCtx)
			}
		}
	}()
	defer func() { stopObserver(); <-observerDone }()
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		s.inspectSession(true)
		s.mu.Lock()
		if ctx.Err() != nil {
			s.mu.Unlock()
			return
		}
		var retry *ConnectRequest
		attempt, epoch := 0, uint64(0)
		if s.cmd == nil && s.desired != nil && s.desired.Settings.Reconnect && !s.reconnectAt.IsZero() && !time.Now().Before(s.reconnectAt) && s.reconnectAttempts < maxReconnectAttempts {
			request := *s.desired
			attempt = s.reconnectAttempts + 1
			if !s.closing && s.controlCancel == nil {
				retry = &request
				epoch = s.controlGeneration
			}
		}
		if s.cmd != nil && s.state == "running" && time.Since(s.connectedAt) >= 30*time.Second {
			s.reconnectAttempts = 0
		}
		s.publishStatusLocked()
		s.mu.Unlock()
		if retry != nil {
			s.automaticReconnect(ctx, epoch, *retry, attempt)
		} else {
			s.refreshStatsContext(ctx)
		}
	}
}
func (s *service) status() map[string]any {
	s.inspectProcess()
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.statusView()
}
func (s *service) statusView() map[string]any {
	mode := map[bool]string{true: "tun", false: "proxy"}[s.tun]
	if s.desired != nil && s.desired.Settings.Mode != "" {
		mode = s.desired.Settings.Mode
	}
	var at any
	uptime := int64(0)
	if !s.connectedAt.IsZero() {
		at = s.connectedAt.Format(time.RFC3339)
		uptime = int64(time.Since(s.connectedAt).Seconds())
	}
	port := s.proxyPort
	if port == 0 {
		port = 2080
	}
	engine := "sing-box"
	if s.xrayCmd != nil {
		engine = "sing-box+xray"
	}
	state, verified, latency := s.state, s.verified, s.latencyMs
	message := s.lastError
	if failure := s.deadCoreLocked(); state == "running" && failure != "" {
		state, verified, latency, message = "error", false, nil, failure
	}
	if state != "running" || !verified || !verificationFresh(s.verifiedAt) {
		verified, latency = false, nil
	}
	engineState := "stopped"
	ruleDigest := ""
	switch state {
	case "running":
		engineState = "running"
		ruleDigest = s.activeRuleDigest
	case "error":
		engineState = "error"
	}
	if pin := s.endpoint; pin != nil {
		// Keep the check or control error intact when the route recovers.
		if message == "" {
			message = pin.Message
		} else if state == "running" && pin.NeedsReconnect && pin.Message != "" && message != pin.Message {
			message = pin.Message + "\n" + message
		}
	}
	// A stopped core may still have a target for /v1/reconnect, even
	// when automatic retries are disabled. An explicit stop forgets it.
	pending := s.starting || state != "running" && s.desired != nil
	var leaseVersion udpLeaseVersion
	var serviceOwnerVersion int
	if s.supportsLinuxTunUDPLease() {
		leaseVersion = linuxTunUDPLeaseVersion
		if s.serviceMode == "systemd" && s.linuxOwnerUID != 0 {
			serviceOwnerVersion = 1
		}
	}
	return map[string]any{
		// Capabilities apply to a future TUN session, even while stopped.
		"processRouteGuard":        s.processRouteGuard(runtime.GOOS),
		"windowsTunOwnerVersion":   s.windowsTunOwnerVersion(runtime.GOOS),
		"linuxTunUdpLease":         leaseVersion != 0,
		"linuxTunUdpLeaseVersion":  leaseVersion,
		"linuxServiceOwnerVersion": serviceOwnerVersion,
		"linuxKillSwitchVersion":   s.killSwitchVersion(),
		"profileSourceSupported":   true, "activeSource": s.activeSource,
		"activeRuleDigest": ruleDigest, "connectionPending": pending,
		"endpoint": s.endpoint.status(), "state": state, "error": message, "mode": mode,
		"proxy": fmt.Sprintf("127.0.0.1:%d", port), "connectedAt": at, "uptimeSeconds": uptime,
		"verified": verified, "latencyMs": latency, "activeProfile": s.activeProfile,
		"uploadTotal": s.uploadTotal, "downloadTotal": s.downloadTotal,
		"uploadRate": s.uploadRate, "downloadRate": s.downloadRate,
		"tunAllowed": s.tun, "reconnectAttempts": s.reconnectAttempts, "xrayAvailable": s.xray != "",
		"engine": engine, "engineState": engineState, "serviceMode": s.serviceMode,
	}
}
func probeContext(parent context.Context, uri string) map[string]any {
	out, err := endpointOutbound(uri)
	if err != nil {
		return map[string]any{"ok": false, "error": err.Error(), "kind": "tcp", "latencyMs": nil}
	}
	if out["type"] == "wireguard" {
		return map[string]any{"ok": false, "error": "Для WireGuard недоступна TCP-проверка", "kind": "tcp", "latencyMs": nil}
	}
	if out["type"] == "hysteria2" {
		return map[string]any{"ok": false, "error": "TCP-проверка неприменима к UDP-протоколу Hysteria 2; используйте проверку соединения", "kind": "tcp", "latencyMs": nil}
	}
	if out["xhttp_network"] == "udp" {
		return map[string]any{"ok": false, "error": "TCP-проверка неприменима к XHTTP через HTTP/3 (UDP); используйте проверку соединения", "kind": "tcp", "latencyMs": nil}
	}
	start := time.Now()
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	defer cancel()
	dialer := net.Dialer{}
	conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(out["server"].(string), strconv.Itoa(out["server_port"].(int))))
	if err != nil {
		return map[string]any{"ok": false, "error": "TCP-порт сервера недоступен", "kind": "tcp", "latencyMs": nil}
	}
	_ = conn.Close()
	return map[string]any{"ok": true, "error": "", "kind": "tcp", "latencyMs": time.Since(start).Milliseconds()}
}

func (s *service) handler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+s.token)) != 1 {
		w.WriteHeader(401)
		_ = json.NewEncoder(w).Encode(map[string]string{"error": "Неверный токен службы"})
		return
	}
	if r.URL.Path == "/v1/guard/plan" {
		s.handleGuardPlan(w, r)
		return
	}
	if r.URL.Path == "/v1/guard" || r.URL.Path == "/v1/guard/verify" {
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		if r.URL.Path == "/v1/guard/verify" {
			state, filter := verifyTUNGuard(r.Context())
			_ = json.NewEncoder(w).Encode(map[string]string{"state": state, "filter": filter})
			return
		}
		_ = json.NewEncoder(w).Encode(guardJournalResponse())
		return
	}
	if r.URL.Path == "/v1/routes" && r.Method == http.MethodGet {
		s.liveRoutes(w, r)
		return
	}
	if r.URL.Path == "/v1/geodata/import" {
		s.handleGeoImport(w, r)
		return
	}
	if r.URL.Path == "/v1/geodata" {
		s.handleGeo(w, r)
		return
	}
	if r.URL.Path == "/v1/logs" && r.Method == "GET" {
		_ = json.NewEncoder(w).Encode(map[string]any{"entries": s.logs.entries()})
		return
	}
	if r.URL.Path == "/v1/wireguard" && r.Method == http.MethodPost {
		var req struct {
			Config string `json:"config"`
		}
		if err := decodeBody(w, r, &req); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": err.Error()})
			return
		}
		p, err := wireguardprofile.Import(req.Config)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]string{"endpoint": p.Authority()})
		return
	}
	if r.URL.Path == "/v1/probe" && r.Method == "POST" {
		var req struct {
			URI string `json:"uri"`
		}
		if err := decodeBody(w, r, &req); err != nil {
			w.WriteHeader(400)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(probeContext(r.Context(), req.URI))
		return
	}
	if s.handleControl(w, r) {
		return
	}
	if r.Method == "POST" && r.URL.Path == "/v1/check" {
		s.ensureStatusCache()
		if snapshot, err := s.checkContext(r.Context()); err != nil {
			s.writeControlError(w, err)
		} else {
			_, _ = w.Write(snapshot)
		}
		return
	}
	if r.Method == "POST" && r.URL.Path == "/v1/logs/clear" {
		s.logs.clear()
		s.writeStatus(w)
		return
	}
	w.WriteHeader(http.StatusNotFound)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": "Неизвестный метод API"})
}

type daemonConfig struct {
	core, xray, tokenFile, interfaceName string
	tunAllowed                           bool
	managedBy                            string
}

// A terminal, desktop or CI worker may itself be a systemd unit. Neither
// INVOCATION_ID nor a journal stream identifies the installed Velum service.
// Classify a malformed helper setting as managed, so its UID check fails
// closed rather than falling back to the standalone process scanner.
func (cfg daemonConfig) launchMode() string {
	if cfg.managedBy != "" {
		return cfg.managedBy
	}
	if runtime.GOOS == "linux" {
		_, ownerConfigured := os.LookupEnv("VELUM_OWNER_UID")
		if ownerConfigured || filepath.Clean(cfg.tokenFile) == "/etc/velum/token" {
			return "systemd"
		}
	}
	return "console"
}

type daemonRuntime struct {
	svc      *service
	server   *http.Server
	listener net.Listener
	dir      string
}

func defaultTokenFile() string {
	if value := os.Getenv("VELUM_TOKEN_FILE"); value != "" {
		return value
	}
	if runtime.GOOS != "windows" {
		return ""
	}
	if data := os.Getenv("ProgramData"); data != "" {
		path := filepath.Join(data, "Velum", "token")
		if _, err := os.Stat(path); err == nil {
			return path
		}
	}
	if home := os.Getenv("USERPROFILE"); home != "" {
		return filepath.Join(home, ".config", "velum", "token")
	}
	return ""
}

func resolvePaths(cfg *daemonConfig) error {
	if cfg.managedBy == "windows-service" {
		// The installer already resolved and validated the complete command.
		// An omitted --xray means no companion, even after a later restart.
		if !filepath.IsAbs(cfg.core) || !filepath.IsAbs(cfg.tokenFile) ||
			cfg.xray != "" && !filepath.IsAbs(cfg.xray) {
			return errors.New("SCM requires explicit absolute core, token and optional Xray paths")
		}
		return nil
	}
	if cfg.core == "" {
		executable, err := os.Executable()
		if err != nil {
			return err
		}
		name := "sing-box"
		if runtime.GOOS == "windows" {
			name += ".exe"
		}
		cfg.core = filepath.Join(filepath.Dir(executable), name)
		if info, err := os.Stat(cfg.core); err != nil || !info.Mode().IsRegular() {
			if located, err := exec.LookPath(name); err == nil {
				cfg.core = located
			}
		}
	}
	if cfg.xray == "" {
		name := "xray"
		if runtime.GOOS == "windows" {
			name += ".exe"
		}
		candidate := filepath.Join(filepath.Dir(cfg.core), name)
		if info, err := os.Stat(candidate); err == nil && info.Mode().IsRegular() {
			cfg.xray = candidate
		}
	}
	if cfg.tokenFile == "" {
		cfg.tokenFile = defaultTokenFile()
	}
	return nil
}

const coreVersionLine = "sing-box version 1.12.12\n"

// Only a release core with the verified Windows owner implementation may
// advertise this tag. The version output describes compatibility, not trust.
func hasWindowsProcessOwner(version string, info *buildinfo.BuildInfo) bool {
	if !hasSingReplacement(info, "./velum-win-owner2") {
		return false
	}
	// sing-box 1.12.12 prints Environment, optional Tags, optional Revision,
	// then CGO. Reject ambiguous output, including multiple Tags lines.
	body, ok := strings.CutPrefix(version, coreVersionLine+"\nEnvironment: ")
	if !ok {
		return false
	}
	env, rest, ok := strings.Cut(body, "\nTags: ")
	goVersion, arch, windows := strings.Cut(env, " windows/")
	if !ok || !windows || goVersion == "" || arch == "" || strings.ContainsAny(env, "\r\n") || strings.ContainsAny(arch, " /\t") {
		return false
	}
	tags, tail, _ := strings.Cut(rest, "\n")
	if strings.HasPrefix(tail, "Revision: ") {
		_, tail, _ = strings.Cut(tail, "\n")
	}
	if tail != "CGO: disabled\n" && tail != "CGO: enabled\n" {
		return false
	}
	found, gvisor := false, false
	for tag := range strings.SplitSeq(tags, ",") {
		tag = strings.TrimSpace(tag)
		if tag == "" || strings.ContainsAny(tag, " \t\r") || strings.HasSuffix(tag, "_lab") {
			return false
		}
		if tag == "with_gvisor" {
			if gvisor {
				return false
			}
			gvisor = true
		}
		if strings.HasPrefix(tag, "velum_process_owner_") {
			if found || tag != "velum_process_owner_v2" {
				return false
			}
			found = true
		}
	}
	return found && gvisor
}

func prepareDaemon(cfg daemonConfig) (*daemonRuntime, error) {
	if err := initChildJob(); err != nil {
		return nil, err
	}
	if err := resolvePaths(&cfg); err != nil {
		return nil, err
	}
	if cfg.tokenFile == "" {
		return nil, errors.New("token file is required")
	}
	if err := validateXrayExecutable(cfg.xray); err != nil {
		return nil, err
	}
	if err := (ConnectionSettings{Interface: cfg.interfaceName}).Validate(cfg.tunAllowed); err != nil {
		return nil, err
	}
	if !filepath.IsAbs(cfg.core) {
		return nil, errors.New("core path must be absolute")
	}
	info, err := os.Stat(cfg.core)
	if err != nil || !info.Mode().IsRegular() {
		return nil, errors.New("sing-box executable not found")
	}
	vctx, vcancel := context.WithTimeout(context.Background(), 5*time.Second)
	version, verr := exec.CommandContext(vctx, cfg.core, "version").Output()
	vcancel()
	if verr != nil || !strings.Contains(string(version), coreVersionLine) {
		return nil, errors.New("requires sing-box 1.12.12; rebuild using make core")
	}
	if cfg.tunAllowed && runtime.GOOS == "linux" {
		_, metadata, _ := strings.Cut(string(version), "\nTags: ")
		tags, _, _ := strings.Cut(metadata, "\n")
		if !slices.Contains(strings.Split(strings.ReplaceAll(tags, " ", ""), ","), "with_gvisor") {
			return nil, errors.New("Linux TUN requires sing-box built with gVisor; rebuild and reinstall using make core")
		}
	}
	ti, err := os.Stat(cfg.tokenFile)
	if err != nil || !ti.Mode().IsRegular() || ti.Size() > 256 || (runtime.GOOS != "windows" && ti.Mode().Perm()&0077 != 0) {
		return nil, errors.New("token file must be a private regular file (0600)")
	}
	b, err := os.ReadFile(cfg.tokenFile)
	if err != nil {
		return nil, err
	}
	token := strings.TrimSpace(string(b))
	if len(token) < 32 {
		return nil, errors.New("token must contain at least 32 characters")
	}
	dir, err := os.MkdirTemp("", "velum-core-")
	if err != nil {
		return nil, err
	}
	managedBy := cfg.launchMode()
	if err := recoverAllowedTUN(cfg.tunAllowed); err != nil {
		_ = os.RemoveAll(dir)
		return nil, err
	}
	s := &service{geoDir: geoDirectory(managedBy, dir), xray: cfg.xray, core: cfg.core, interfaceName: cfg.interfaceName, tun: cfg.tunAllowed, dir: dir, token: token, state: "disconnected", serviceMode: managedBy}
	if cfg.tunAllowed && (runtime.GOOS == "linux" || runtime.GOOS == "windows") {
		info, err := buildinfo.ReadFile(cfg.core)
		s.linuxTunUDPLease = runtime.GOOS == "linux" && err == nil && hasLinuxTunUDPLease(info)
		if s.linuxTunUDPLease && managedBy == "systemd" && hasLinuxOwnerClient(info) {
			s.linuxOwnerUID = linuxOwnerUID()
		}
		s.windowsProcessOwner = runtime.GOOS == "windows" && err == nil && hasWindowsProcessOwner(string(version), info)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:27841")
	if err != nil {
		_ = os.RemoveAll(dir)
		return nil, err
	}
	server := &http.Server{Handler: http.HandlerFunc(s.handler), ReadHeaderTimeout: 3 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 30 * time.Second, IdleTimeout: 15 * time.Second, MaxHeaderBytes: 4096}
	return &daemonRuntime{svc: s, server: server, listener: listener, dir: dir}, nil
}

func (d *daemonRuntime) serve(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	// Admission and accounting use their own short lock. No service code
	// runs under it, and every accepted handler is joined before dir removal.
	var admission sync.Mutex
	var handlers sync.WaitGroup
	accepting := true
	handler := d.server.Handler
	d.server.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		admission.Lock()
		if !accepting || ctx.Err() != nil {
			admission.Unlock()
			http.Error(w, "Velum is shutting down", http.StatusServiceUnavailable)
			return
		}
		handlers.Add(1)
		admission.Unlock()
		defer handlers.Done()
		handler.ServeHTTP(w, r)
	})
	d.server.BaseContext = func(net.Listener) context.Context { return ctx }

	monitorDone := make(chan struct{})
	go func() { defer close(monitorDone); d.svc.monitor(ctx) }()
	serverClosed := make(chan struct{})
	go func() {
		defer close(serverClosed)
		<-ctx.Done()
		_ = d.server.Close()
	}()

	err := d.server.Serve(d.listener)
	admission.Lock()
	accepting = false
	admission.Unlock()
	cancel()
	d.svc.mu.Lock()
	tunWasActive := d.svc.tunActive
	d.svc.mu.Unlock()
	stopErr := d.svc.shutdown()
	<-serverClosed
	handlers.Wait()
	<-monitorDone
	if stopErr == nil {
		cleanupNetworkState(tunWasActive)
		_ = os.RemoveAll(d.dir)
	}
	if err != nil && err != http.ErrServerClosed {
		return errors.Join(err, stopErr)
	}
	return stopErr
}

func main() {
	if handled, err := runTUNCommand(os.Args[1:]); handled {
		if err != nil {
			log.Print(err)
			os.Exit(1)
		}
		return
	}
	core := flag.String("core", "", "Absolute path to trusted sing-box 1.12.12 (default: beside the executable)")
	tokenFile := flag.String("token-file", "", "Existing private token file")
	tun := flag.Bool("tun", false, "Allow TUN (requires network privileges)")
	interfaceName := flag.String("interface", "", "Bind outbound sockets to this existing interface")
	xray := flag.String("xray", "", "Absolute path to trusted optional Xray executable for XHTTP")
	serviceAction := flag.String("service", "", "Windows service action: install, uninstall or run")
	serviceAccount := flag.String("service-account", "", "Optional Windows service account (default: LocalSystem)")
	var guiStdin bool
	if runtime.GOOS == "linux" {
		flag.BoolVar(&guiStdin, "gui-stdin", false, "Run a console proxy while the GUI keeps stdin open and silent")
	}
	flag.Parse()
	cfg := daemonConfig{core: *core, xray: *xray, tokenFile: *tokenFile, interfaceName: *interfaceName, tunAllowed: *tun}
	if guiStdin {
		if err := runGUIProxy(cfg); err != nil {
			// GUI startup uses only the ready marker and exit status.
			os.Exit(1)
		}
		return
	}
	if *serviceAction != "" {
		if err := runServiceAction(*serviceAction, cfg, *serviceAccount); err != nil {
			log.Fatal(err)
		}
		return
	}
	runtime, err := prepareDaemon(cfg)
	if err != nil {
		log.Fatal(err)
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	fmt.Println("Velum API: 127.0.0.1:27841")
	if err := runtime.serve(ctx); err != nil {
		log.Print(err)
	}
}
