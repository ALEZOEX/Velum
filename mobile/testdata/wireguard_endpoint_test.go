// Copied into the private sing-box module only by build-android-core.sh --test.
package wireguard

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"net"
	"net/netip"
	"testing"

	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service/pause"
	"github.com/sagernet/wireguard-go/device"
)

// Use the real WireGuard device with an in-memory outer transport. No
// keepalive or application packet is sent to the synthetic peer.
type memoryDialer struct{ conn net.Conn }

func (d memoryDialer) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return d.conn, nil
}

func (memoryDialer) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, errors.New("unexpected unconnected socket")
}

func TestWireGuardPinnedPeerAndSingleDevice(t *testing.T) {
	local, remote := net.Pipe()
	defer local.Close()
	defer remote.Close()
	const pin = "192.0.2.1:51820"
	pub := device.NoisePublicKey{9}
	ep, err := NewEndpoint(EndpointOptions{
		Context:    pause.WithDefaultManager(context.Background()),
		Logger:     logger.NOP(),
		Dialer:     memoryDialer{local},
		Workers:    1,
		Address:    []netip.Prefix{netip.MustParsePrefix("10.77.0.2/32")},
		PrivateKey: base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32)),
		Peers: []PeerOptions{{
			Endpoint:   M.SocksaddrFromNetIP(netip.MustParseAddrPort(pin)),
			PublicKey:  base64.StdEncoding.EncodeToString(pub[:]),
			AllowedIPs: []netip.Prefix{netip.MustParsePrefix("10.77.0.0/24")},
		}},
	})
	if err != nil {
		t.Fatal("cannot prepare the userspace endpoint")
	}
	defer ep.Close()
	if ep.tunDevice != nil || ep.device != nil {
		t.Fatal("WireGuard allocated a device before start")
	}
	if ep.Start(false) != nil || ep.device == nil {
		t.Fatal("cannot start the in-memory WireGuard device")
	}
	first := ep.device
	if ep.Start(true) != nil || ep.Start(false) != nil || ep.device != first {
		t.Fatal("post-start or repeated start replaced the WireGuard device")
	}
	peer := first.LookupPeer(pub)
	if peer == nil {
		t.Fatal("missing configured peer")
	}
	// This is the peer update hook used for authenticated packets. Check the
	// effective endpoint after attempts to change either half of the pin.
	for _, moved := range []string{"192.0.2.2:51820", "192.0.2.1:51821"} {
		addr, err := first.Bind().ParseEndpoint(moved)
		if err != nil {
			t.Fatal("invalid alternate peer in test")
		}
		peer.SetEndpointFromPacket(addr)
		var state bytes.Buffer
		err = first.IpcGetOperation(&state)
		ok := bytes.Contains(state.Bytes(), []byte("\nendpoint="+pin+"\n"))
		clear(state.Bytes())
		if err != nil || !ok {
			t.Fatal("authenticated roaming replaced the configured IP or port")
		}
	}
}
