//go:build windows

package process

import (
	"net/netip"
	"testing"
)

func TestVelumWindowsOwnerUDP(t *testing.T) {
	addr := netip.MustParseAddrPort
	v4 := addr("192.0.2.1:50000")
	v6 := addr("[2001:db8::1]:50000")
	mapped := addr("[::ffff:192.0.2.1]:50000")
	any4 := addr("0.0.0.0:50000")
	any6 := addr("[::]:50000")
	scopedAny := addr("[::%7]:50000")
	scopedMapped := addr("[::ffff:192.0.2.1%7]:50000")
	exact := socketRow{local: v4, pid: 101}
	for _, tc := range []struct {
		name   string
		source netip.AddrPort
		rows   []socketRow
		want   uint32 // Zero requires a lookup error.
	}{
		{"IPv4", v4, []socketRow{exact}, 101},
		{"IPv6", v6, []socketRow{{local: v6, pid: 102}}, 102},
		{"mapped source", mapped, []socketRow{exact}, 101},
		{"mapped row", v4, []socketRow{{local: mapped, pid: 103}}, 103},
		{"mapped source with scope", scopedMapped, []socketRow{exact}, 0},
		{"mapped row with scope", v4, []socketRow{{local: scopedMapped, pid: 103}}, 0},
		{"scoped wildcard source", scopedAny, []socketRow{{local: any6, pid: 104}}, 0},
		{"scoped wildcard conflict", v4, []socketRow{exact, {local: scopedAny, pid: 105}}, 0},
		{"unrelated scoped row", v4, []socketRow{{local: addr("[::ffff:192.0.2.2%7]:50000"), pid: 106}, exact}, 101},
		{"IPv4 wildcard", v4, []socketRow{{local: any4, pid: 104}}, 104},
		{"IPv6 wildcard", v6, []socketRow{{local: any6, pid: 105}}, 105},
		{"unknown IPV6_V6ONLY", v4, []socketRow{{local: any6, pid: 106}}, 0},
		{"same owner", v4, []socketRow{exact, {local: any6, pid: 101}}, 101},
		{"other owners on unrelated endpoints", v4, []socketRow{
			{local: addr("192.0.2.2:50000"), pid: 107},
			{local: addr("[::]:50001"), pid: 108},
			exact,
		}, 101},
		{"empty table", v4, nil, 0},
		{"IPv4 wildcard excludes IPv6", v6, []socketRow{{local: any4, pid: 109}}, 0},
		{"conflicting listeners", v4, []socketRow{exact, {local: v4, pid: 110}}, 0},
		{"dual stack conflict", v4, []socketRow{{local: any6, pid: 111}, exact}, 0},
		{"unknown PID", v4, []socketRow{{local: v4, pid: 0}}, 0},
		{"system PID", v6, []socketRow{{local: v6, pid: 4}}, 0},
		{"unknown wildcard owner", v4, []socketRow{exact, {local: any4, pid: 0}}, 0},
		{"system wildcard owner", v4, []socketRow{{local: any6, pid: 4}, exact}, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dst := addr("198.51.100.1:53")
			if tc.source.Addr().Unmap().Is6() {
				dst = addr("[2001:db8::2]:53")
			}
			got, err := matchSocketPID("udp", tc.source, dst, tc.rows)
			if tc.want == 0 {
				if err == nil || got != 0 {
					t.Fatalf("expected lookup error, got PID %d", got)
				}
				return
			}
			if err != nil || got != tc.want {
				t.Fatalf("got PID %d, error %v, want PID %d", got, err, tc.want)
			}
		})
	}
}
