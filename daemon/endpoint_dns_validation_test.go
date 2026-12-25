package main

import (
	"context"
	"encoding/binary"
	"errors"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

func TestEndpointDNSMalformedAddressLength(t *testing.T) {
	ips := []netip.Addr{netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("2001:db8::1")}
	for _, tc := range []struct {
		name   string
		kind   dnsmessage.Type
		length uint16
	}{
		{"short A", dnsmessage.TypeA, 3},
		{"long A", dnsmessage.TypeA, 5},
		{"short AAAA", dnsmessage.TypeAAAA, 15},
		{"long AAAA", dnsmessage.TypeAAAA, 17},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := endpointDNSServer(t, func(q dnsmessage.Message, _ bool) []byte {
				packet := packEndpointReply(t, endpointDNSReply(q, ips, 30))
				if q.Questions[0].Type == tc.kind {
					// Change only RDLENGTH. The original address bytes are still present.
					size := 4
					if tc.kind == dnsmessage.TypeAAAA {
						size = 16
					}
					binary.BigEndian.PutUint16(packet[len(packet)-size-2:], tc.length)
				}
				return packet
			})
			if a, err := lookupEndpointServer(t.Context(), server, "endpoint.example."); err == nil || len(a.IPs) != 0 {
				t.Fatalf("malformed answer returned %+v, %v", a, err)
			}
		})
	}
}

func endpointTestCNAME(from, to string, ttl uint32) dnsmessage.Resource {
	return dnsmessage.Resource{
		Header: dnsmessage.ResourceHeader{Name: dnsmessage.MustNewName(from), Class: dnsmessage.ClassINET, TTL: ttl},
		Body:   &dnsmessage.CNAMEResource{CNAME: dnsmessage.MustNewName(to)},
	}
}

func TestEndpointDNSConflictingAliases(t *testing.T) {
	const host, alias, next = "endpoint.example.", "alias.example.", "next.example."
	address := func(owner string) dnsmessage.Resource {
		return dnsmessage.Resource{
			Header: dnsmessage.ResourceHeader{Name: dnsmessage.MustNewName(owner), Class: dnsmessage.ClassINET, TTL: 30},
			Body:   &dnsmessage.AResource{A: [4]byte{192, 0, 2, 1}},
		}
	}
	for _, tc := range []struct {
		name  string
		first []dnsmessage.Resource
	}{
		{"CNAME and address", []dnsmessage.Resource{endpointTestCNAME(host, alias, 2), address(host)}},
		{"multiple targets", []dnsmessage.Resource{endpointTestCNAME(host, next, 2), endpointTestCNAME(host, alias, 2), address(alias)}},
		{"cycle across packets", []dnsmessage.Resource{endpointTestCNAME(host, alias, 2), endpointTestCNAME(alias, next, 1)}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := endpointDNSServer(t, func(q dnsmessage.Message, _ bool) []byte {
				r := endpointDNSReply(q, nil, 0)
				if q.Questions[0].Type == dnsmessage.TypeA {
					r.Answers = tc.first
					if q.Questions[0].Name.String() == next {
						r.Answers = []dnsmessage.Resource{endpointTestCNAME(next, alias, 2), address(alias)}
					}
				}
				return packEndpointReply(t, r)
			})
			if a, err := lookupEndpointServer(t.Context(), server, host); err == nil || len(a.IPs) != 0 {
				t.Fatalf("inconsistent chain returned %+v, %v", a, err)
			}
		})
	}
}

func TestEndpointDNSPartialFamilyFailure(t *testing.T) {
	for _, tc := range []struct {
		name string
		code dnsmessage.RCode
	}{
		{"NXDOMAIN", dnsmessage.RCodeNameError},
		{"SERVFAIL", dnsmessage.RCodeServerFailure},
		{"cancellation", dnsmessage.RCodeSuccess},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			server := endpointDNSServer(t, func(q dnsmessage.Message, _ bool) []byte {
				r := endpointDNSReply(q, []netip.Addr{netip.MustParseAddr("192.0.2.1")}, 30)
				if q.Questions[0].Type == dnsmessage.TypeAAAA {
					if tc.code == dnsmessage.RCodeSuccess {
						cancel()
						return nil
					}
					r.RCode = tc.code
				}
				return packEndpointReply(t, r)
			})
			a, err := lookupEndpointServer(ctx, server, "endpoint.example.")
			if len(a.IPs) != 0 || err == nil || (tc.code == dnsmessage.RCodeSuccess && !errors.Is(err, context.Canceled)) ||
				(tc.code != dnsmessage.RCodeSuccess && !strings.Contains(err.Error(), tc.name)) {
				t.Fatalf("partial answer returned %+v, %v", a, err)
			}
		})
	}
}

func TestEndpointDNSExpiredContext(t *testing.T) {
	ctx, cancel := context.WithDeadline(t.Context(), time.Now().Add(-time.Second))
	defer cancel()
	server := endpointDNSServer(t, func(q dnsmessage.Message, _ bool) []byte {
		t.Error("expired lookup sent a DNS question")
		return nil
	})
	if a, err := lookupEndpointServer(ctx, server, "endpoint.example."); !errors.Is(err, context.DeadlineExceeded) || len(a.IPs) != 0 {
		t.Fatalf("expired request returned %+v, %v", a, err)
	}
}

func TestEndpointDNSLifetimeAcrossReplies(t *testing.T) {
	const host = "endpoint.example."
	ips := []netip.Addr{netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("2001:db8::1")}
	for _, tc := range []struct {
		name          string
		aTTL, aaaaTTL uint32
		wantTTL       time.Duration
		expired       bool
	}{
		{"A expired", 1, 30, 0, true},
		{"zero AAAA cannot hide expired A", 1, 0, 0, true},
		{"A aged", 3, 30, 2 * time.Second, false},
		{"zero A valid for one transaction", 0, 30, 0, false},
		{"AAAA younger and shorter", 30, 2, 2 * time.Second, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var seconds atomic.Int64
			now := func() time.Time { return time.Unix(seconds.Load(), 0) }
			server := endpointDNSServer(t, func(q dnsmessage.Message, _ bool) []byte {
				ttl := tc.aTTL
				if q.Questions[0].Type == dnsmessage.TypeAAAA {
					seconds.Store(1)
					ttl = tc.aaaaTTL
				}
				return packEndpointReply(t, endpointDNSReply(q, ips, ttl))
			})
			a, err := lookupEndpointFamilies(t.Context(), server, host, now)
			if tc.expired {
				if err == nil || !strings.Contains(err.Error(), "expired") || len(a.IPs) != 0 {
					t.Fatalf("expired A returned after AAAA: %+v, %v", a, err)
				}
			} else if err != nil || len(a.IPs) != 2 || a.TTL != tc.wantTTL {
				t.Fatalf("want two addresses with TTL %v, got %+v, %v", tc.wantTTL, a, err)
			}
		})
	}
}

func TestEndpointDNSCNAMEAcrossPackets(t *testing.T) {
	const host, alias, next = "endpoint.example.", "alias.example.", "next.example."
	ip := netip.MustParseAddr("2001:db8::1")
	var seconds atomic.Int64
	now := func() time.Time { return time.Unix(seconds.Load(), 0) }
	server := endpointDNSServer(t, func(q dnsmessage.Message, _ bool) []byte {
		r := endpointDNSReply(q, nil, 0)
		if q.Questions[0].Type == dnsmessage.TypeAAAA {
			switch q.Questions[0].Name.String() {
			case host:
				r.Answers = []dnsmessage.Resource{
					endpointTestCNAME(alias, next, 10),
					endpointTestCNAME(host, "ALIAS.example.", 2),
					endpointTestCNAME(host, alias, 20),
				}
			case next:
				seconds.Store(1)
				r = endpointDNSReply(q, []netip.Addr{ip}, 30)
			}
		}
		return packEndpointReply(t, r)
	})
	a, err := lookupEndpointFamilies(t.Context(), server, host, now)
	if err != nil || len(a.IPs) != 1 || a.IPs[0] != ip || a.TTL != time.Second {
		t.Fatalf("want IPv6 with remaining CNAME TTL 1s, got %+v, %v", a, err)
	}
}
