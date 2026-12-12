package main

import (
	"velum/daemon/profile"

	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

func detectOutboundInterface(targetHost string) (string, error) {
	if targetHost == "" {
		targetHost = "1.1.1.1"
	}
	if h, _, err := net.SplitHostPort(targetHost); err == nil {
		targetHost = h
	}
	ips, err := net.LookupIP(targetHost)
	if err != nil || len(ips) == 0 {
		return "", errors.New("не удалось разрешить адрес для выбора интерфейса")
	}
	conn, err := net.DialUDP("udp", nil, &net.UDPAddr{IP: ips[0], Port: 53})
	if err != nil {
		return "", err
	}
	defer conn.Close()
	localIP := conn.LocalAddr().(*net.UDPAddr).IP

	ifaces, err := net.Interfaces()
	if err != nil {
		return "", err
	}
	for _, iface := range ifaces {
		nameLower := strings.ToLower(iface.Name)
		if iface.Flags&net.FlagLoopback != 0 || iface.Flags&net.FlagUp == 0 || strings.HasPrefix(nameLower, "velum") {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			var ip net.IP
			switch v := addr.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			if ip != nil && ip.Equal(localIP) {
				return iface.Name, nil
			}
		}
	}
	return "", errors.New("не удалось сопоставить локальный адрес с физическим интерфейсом")
}

func xrayConfig(raw, address, password, interfaceName string) (map[string]any, error) {
	return xrayConfigPinned(raw, address, password, interfaceName, netip.Addr{})
}
func xrayConfigPinned(raw, address, password, interfaceName string, pin netip.Addr) (map[string]any, error) {
	parsed, err := profile.ParseXHTTP(raw)
	if err != nil {
		return nil, err
	}
	port, err := bridgePortNumber(address)
	if err != nil {
		return nil, err
	}
	return parsed.DesktopConfig(pin, port, password, interfaceName)
}

func bridgePortNumber(address string) (int, error) {
	addr, err := netip.ParseAddrPort(address)
	if err != nil || addr.Addr() != netip.MustParseAddr("127.0.0.1") || addr.Port() == 0 {
		return 0, errors.New("Некорректный адрес локального прокси Xray")
	}
	return int(addr.Port()), nil
}

func bridgeOutbound(address, password string) (map[string]any, error) {
	port, err := bridgePortNumber(address)
	if err != nil {
		return nil, err
	}
	out := profile.BridgeOutbound(port, password)
	// The global physical-interface binding must not divert this loopback hop.
	interfaces, e := net.Interfaces()
	if e != nil {
		return nil, e
	}
	for _, iface := range interfaces {
		if iface.Flags&net.FlagLoopback != 0 {
			out["bind_interface"] = iface.Name
			return out, nil
		}
	}
	return nil, errors.New("Не найден loopback-интерфейс для Xray")
}

func validateXrayExecutable(path string) error {
	if path == "" {
		return nil
	}
	if !filepath.IsAbs(path) {
		return errors.New("Xray requires an absolute trusted executable path")
	}
	info, e := os.Stat(path)
	if e != nil || !info.Mode().IsRegular() {
		return errors.New("Xray executable not found")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	output, e := exec.CommandContext(ctx, path, "version").Output()
	if e != nil || !strings.HasPrefix(string(output), "Xray 26.10.31 ") {
		return errors.New("requires Xray 26.10.31; build using make xray")
	}
	return nil
}

func writeCheckedXray(executable, path string, cfg map[string]any) error {
	return writeCheckedXrayContext(context.Background(), executable, path, cfg)
}

func writeCheckedXrayContext(parent context.Context, executable, path string, cfg map[string]any) error {
	data, e := json.Marshal(cfg)
	if e != nil {
		return e
	}
	if e = os.WriteFile(path, data, 0600); e != nil {
		return e
	}
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	check := exec.CommandContext(ctx, executable, "run", "-test", "-config", path)
	check.WaitDelay = time.Second
	if check.Run() != nil {
		return errors.New("Xray отклонил конфигурацию XHTTP; проверьте параметры ссылки")
	}
	return nil
}

func stopProcess(cmd *exec.Cmd, done chan struct{}) error {
	if cmd == nil {
		return nil
	}
	select {
	case <-done:
		return nil
	default:
	}
	interruptProcess(cmd)
	grace := time.NewTimer(4 * time.Second)
	defer grace.Stop()
	select {
	case <-done:
		return nil
	case <-grace.C:
	}
	if cmd.Process != nil {
		if err := cmd.Process.Kill(); err != nil && !errors.Is(err, os.ErrProcessDone) {
			return fmt.Errorf("не удалось завершить %s: %w", filepath.Base(cmd.Path), err)
		}
	}
	// WaitDelay bounds pipe drain after exit. The kernel may still defer
	// completing a kill. In that case the caller keeps ownership and retries.
	killed := time.NewTimer(2 * time.Second)
	defer killed.Stop()
	select {
	case <-done:
		return nil
	case <-killed.C:
		return fmt.Errorf("%s не завершился после принудительной остановки", filepath.Base(cmd.Path))
	}
}

// A TCP accept alone also succeeds against an HTTP listener (including the
// statistics API). Negotiate only the SOCKS5 authentication method. Never
// send the bridge password or issue an outbound CONNECT during this probe.
func checkBridge(conn net.Conn) error {
	if _, err := conn.Write([]byte{5, 1, 2}); err != nil {
		return err
	}
	var answer [2]byte
	if _, err := io.ReadFull(conn, answer[:]); err != nil {
		return err
	}
	if answer != [2]byte{5, 2} {
		return errors.New("ожидался SOCKS5 с паролем")
	}
	return nil
}

func startXrayContext(ctx context.Context, executable, path, address string, logs *logBuffer, probe func(net.Conn) error) (*exec.Cmd, chan struct{}, error) {
	if err := ctx.Err(); err != nil {
		return nil, nil, err
	}
	cmd := exec.Command(executable, "run", "-config", path)
	cmd.Stdout = logs
	cmd.Stderr = logs
	cmd.WaitDelay = time.Second
	configureChild(cmd)
	if e := cmd.Start(); e != nil {
		return nil, nil, errors.New("Не удалось запустить Xray")
	}
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	ready, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	dialer := net.Dialer{Timeout: 100 * time.Millisecond}
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ready.Done():
			return cmd, done, fmt.Errorf("Локальный прокси Xray не запустился: %w", ready.Err())
		case <-done:
			return nil, nil, errors.New("Xray завершился при запуске. Проверьте журнал")
		case <-ticker.C:
		}
		connection, e := dialer.DialContext(ready, "tcp4", address)
		if e != nil {
			continue
		}
		if e = connection.SetDeadline(time.Now().Add(500 * time.Millisecond)); e == nil {
			stop := context.AfterFunc(ready, func() { connection.Close() })
			e = probe(connection)
			stop()
		}
		connection.Close()
		if ready.Err() != nil {
			return cmd, done, ready.Err()
		}
		if e != nil {
			return cmd, done, fmt.Errorf("Проверка локального прокси Xray не прошла: %w", e)
		}
		select {
		case <-done:
			return nil, nil, errors.New("Xray завершился при запуске. Проверьте журнал")
		default:
			return cmd, done, ready.Err()
		}
	}
}
