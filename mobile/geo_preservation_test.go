//go:build geo_review && velum_overlay && with_wireguard && with_gvisor && with_utls

package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
	"velum/daemon/wireguardprofile"
)

func TestMobileGeoRejectedReplacement(t *testing.T) {
	const id = "geosite:zoom"
	entry, ok := geodata.Lookup(id)
	if !ok {
		t.Fatal("missing GeoSite pin")
	}
	root, err := os.OpenRoot(os.Getenv("VELUM_GEO_SNAPSHOTS"))
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	file, err := root.Open(filepath.Join(entry.Version, "geo/geosite/zoom.json"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, int64(entry.Size)+1))
	if err != nil {
		t.Fatal(err)
	}
	set, err := geodata.Parse(id, data)
	if err != nil {
		t.Fatal(err)
	}
	base := t.TempDir()
	if err := setupPlatform(base); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(geoDir(base), 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(geoDir(base), entry.SHA256+".json")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}

	const ip = "192.0.2.1"
	const authority = ip + ":51820"
	const vless = "vless://00000000-0000-4000-8000-000000000001@origin.invalid:443?"
	const xhttp = vless + "security=tls&type=xhttp&path=%2Fa"
	settings := profile.ConnectionSettings{Mode: "tun", RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "geosite", Value: "zoom", Action: "block"},
	}}
	bodies := make(map[string][]byte)
	for name, uri := range map[string]string{
		"XHTTP":     xhttp,
		"Vision":    vless + "security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&flow=xtls-rprx-vision&sni=front.invalid",
		"WireGuard": wireguardprofile.Scheme + authority + "/" + base64.RawURLEncoding.EncodeToString([]byte(wgFixture(t, authority))),
	} {
		body, err := json.Marshal(request{URI: uri, Settings: settings})
		if err != nil {
			t.Fatal(err)
		}
		bodies[name] = body
		if uri == xhttp {
			continue
		}
		cfg, bridge, err := prepareSession(body, ip, base)
		bridge.close()
		if err != nil || bridge != nil {
			t.Fatalf("%s preparation failed: %v", name, err)
		}
		checkMobileGeoRules(t, cfg, []string{id}, []string{id}, map[string]geodata.Set{id: set})
	}

	pin := startOfflineGeoClient(t, bodies["XHTTP"], base, ip, id, set)

	// Alter the digest without changing the JSON structure or file size.
	if err := os.WriteFile(path, bytes.Replace(data, []byte("zoom.us"), []byte("zoom.xx"), 1), 0600); err != nil {
		t.Fatal(err)
	}
	for name, body := range bodies {
		t.Run(name, func(t *testing.T) {
			next, candidate, err := prepareSession(body, ip, base)
			candidate.close()
			if err == nil || !strings.Contains(err.Error(), id) || next != "" || candidate != nil {
				t.Fatalf("corrupted GeoSite did not prevent preparation: %v", err)
			}
			if err := controlXHTTP("tcp4", pin.String(), testSocket{fd: 17}); err != nil {
				t.Fatalf("active route lost socket protection: %v", err)
			}
		})
	}
}

func startOfflineGeoClient(t *testing.T, body []byte, base, ip, id string, set geodata.Set) netip.AddrPort {
	t.Helper()
	// Build the XHTTP client without the Xray listener or a TUN device.
	r, err := parseRequest(body)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.Settings.LoadGeo(t.Context(), geoDir(base)); err != nil {
		t.Fatal(err)
	}
	x, err := profile.ParseXHTTP(r.URI)
	if err != nil {
		t.Fatal(err)
	}
	_, socks, err := x.AndroidConfig(netip.MustParseAddr(ip), 18080)
	if err != nil {
		t.Fatal(err)
	}
	socks["inet4_bind_address"] = "127.0.0.1"
	cfg, err := mobileConfig(r, socks)
	if err != nil {
		t.Fatal(err)
	}
	checkMobileGeoRules(t, cfg, []string{id}, []string{id}, map[string]geodata.Set{id: set})
	var client map[string]json.RawMessage
	if err := json.Unmarshal([]byte(cfg), &client); err != nil {
		t.Fatal(err)
	}
	delete(client, "inbounds")
	wire, err := json.Marshal(client)
	if err != nil {
		t.Fatal(err)
	}
	p := &androidPlatform{fd: -1, name: "test0", index: 42, mtu: 1500, protect: func(fd int32) bool { return fd == 17 }}
	box, routes, err := newMobileService(string(wire), p)
	if err != nil {
		t.Fatal(err)
	}
	pin := netip.MustParseAddrPort(ip + ":443")
	bridge := &xhttpBridge{route: xhttpRoute{endpoint: pin}}
	previous := activeRoute.Load()
	t.Cleanup(func() { activeRoute.Store(previous) })
	slots := sessions{candidate: &session{box: box, routes: routes, platform: p, bridge: bridge}}
	t.Cleanup(func() { slots.close(true) })
	if !slots.start(42) {
		t.Fatal("failed to start the listener-free client")
	}

	return pin
}
