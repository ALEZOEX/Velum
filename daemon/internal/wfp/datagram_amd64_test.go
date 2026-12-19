package wfp

import (
	"bytes"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"testing"
)

// Keep the acceptance rules testable without opening sockets or loading WFP.
type datagramObservation struct {
	written        int
	writeErr       error
	from           netip.AddrPort
	packet         []byte
	readErr        error
	classifiedDrop bool
}

func (o datagramObservation) check(source netip.AddrPort, payload []byte, wantWriteErr error) error {
	if wantWriteErr != nil {
		if !errors.Is(o.readErr, os.ErrDeadlineExceeded) || o.from.IsValid() || len(o.packet) != 0 {
			return fmt.Errorf("expected no datagram after denial, got %d bytes from %v: %v", len(o.packet), o.from, o.readErr)
		}
		// A UDP send may be accepted locally before WFP drops the packet.
		// Neither a receive timeout nor an arbitrary send error proves a block.
		if o.written == len(payload) && o.writeErr == nil && o.classifiedDrop {
			return nil
		}
		if o.written != 0 || !errors.Is(o.writeErr, wantWriteErr) {
			return fmt.Errorf("missing send denial or matching classify drop, wrote %d bytes: %v", o.written, o.writeErr)
		}
		return nil
	}
	if o.writeErr != nil || o.written != len(payload) {
		return fmt.Errorf("sent %d/%d bytes: %v", o.written, len(payload), o.writeErr)
	}
	if o.readErr != nil || o.from != source || !bytes.Equal(o.packet, payload) {
		return fmt.Errorf("expected exact datagram from %v, got %d bytes from %v: %v", source, len(o.packet), o.from, o.readErr)
	}
	return nil
}

func TestHostedDatagramEvidence(t *testing.T) {
	source := netip.MustParseAddrPort("127.0.0.1:50001")
	payload := []byte("abc")
	denied := errors.New("send denied")
	timeout := os.ErrDeadlineExceeded
	for _, tc := range []struct {
		name string
		want error
		obs  datagramObservation
		ok   bool
	}{
		{"delivered", nil, datagramObservation{written: 3, from: source, packet: payload}, true},
		{"short write", nil, datagramObservation{written: 2, from: source, packet: payload}, false},
		{"missing", nil, datagramObservation{written: 3, readErr: timeout}, false},
		{"wrong source", nil, datagramObservation{written: 3, from: netip.MustParseAddrPort("127.0.0.1:50002"), packet: payload}, false},
		{"corrupt", nil, datagramObservation{written: 3, from: source, packet: []byte("abd")}, false},
		{"trailing data", nil, datagramObservation{written: 3, from: source, packet: []byte("abcd")}, false},
		{"blocked", denied, datagramObservation{writeErr: fmt.Errorf("sendto: %w", denied), readErr: timeout}, true},
		{"timeout alone", denied, datagramObservation{writeErr: timeout, readErr: timeout}, false},
		{"silent drop", denied, datagramObservation{written: 3, readErr: timeout}, false},
		{"verified async drop", denied, datagramObservation{written: 3, readErr: timeout, classifiedDrop: true}, true},
		{"drop with delivery", denied, datagramObservation{written: 3, from: source, packet: payload, classifiedDrop: true}, false},
		{"drop with short send", denied, datagramObservation{written: 1, readErr: timeout, classifiedDrop: true}, false},
		{"partial send", denied, datagramObservation{written: 1, writeErr: denied, readErr: timeout}, false},
		{"wrong send error", denied, datagramObservation{writeErr: os.ErrClosed, readErr: timeout}, false},
		{"receive error", denied, datagramObservation{writeErr: denied, readErr: denied}, false},
		{"leaked", denied, datagramObservation{writeErr: denied, from: source, packet: payload}, false},
		{"empty packet", denied, datagramObservation{writeErr: denied, from: source}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := tc.obs.check(source, payload, tc.want); (err == nil) != tc.ok {
				t.Fatalf("want accepted=%t, got %v", tc.ok, err)
			}
		})
	}
}
