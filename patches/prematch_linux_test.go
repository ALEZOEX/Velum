//go:build linux && !android

package route

import (
	"context"
	"errors"
	"net/netip"
	"strings"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/process"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	R "github.com/sagernet/sing-box/route/rule"
	M "github.com/sagernet/sing/common/metadata"
)

type preMatchOwner struct{ calls int }

func (s *preMatchOwner) FindProcessInfo(context.Context, string, netip.AddrPort, netip.AddrPort) (*process.Info, error) {
	s.calls++
	return &process.Info{UserId: -1, ProcessPath: "/app"}, nil
}

type preMatchDNS struct {
	adapter.DNSRouter
	reverse int
	owner   *process.Info
}

func (d *preMatchDNS) LookupReverseMapping(netip.Addr) (string, bool) {
	d.reverse++
	return "", false
}

var errPreMatchDNS = errors.New("test DNS failure")

func (d *preMatchDNS) Lookup(ctx context.Context, _ string, _ adapter.DNSQueryOptions) ([]netip.Addr, error) {
	d.owner = adapter.ContextFrom(ctx).ProcessInfo
	return nil, errPreMatchDNS
}

type preMatchTransport struct {
	adapter.DNSTransportManager
	fake adapter.FakeIPTransport
}

func (d preMatchTransport) FakeIP() adapter.FakeIPTransport { return d.fake }

type preMatchFake struct {
	adapter.FakeIPTransport
	store preMatchStore
}

type preMatchStore struct {
	adapter.FakeIPStore
	found bool
}

func (f *preMatchFake) Store() adapter.FakeIPStore        { return &f.store }
func (f *preMatchStore) Contains(netip.Addr) bool         { return true }
func (f *preMatchStore) Lookup(netip.Addr) (string, bool) { return "test.example", f.found }

func TestVelumPreMatch(t *testing.T) {
	ctx := context.Background()
	logger := log.NewNOPFactory().NewLogger("test")
	rule := func(action, path string) adapter.Rule {
		var opts option.DefaultRule
		opts.Action = action
		opts.RejectOptions.Method = C.RuleActionRejectMethodDefault
		if path != "" {
			opts.ProcessPath = []string{path}
		}
		r, err := R.NewDefaultRule(ctx, logger, opts)
		if err != nil {
			t.Fatal(err)
		}
		return r
	}
	sniff := rule("sniff", "")
	reject := rule("reject", "/app")
	metadata := adapter.InboundContext{InboundType: C.TypeTun, Network: "tcp", Destination: M.ParseSocksaddr("192.0.2.1:25")}
	owner, dns := new(preMatchOwner), new(preMatchDNS)
	r := Router{ctx: ctx, logger: logger, processSearcher: owner, dns: dns, dnsTransport: preMatchTransport{}}
	for _, tc := range []struct {
		name, inbound string
		rules         []adapter.Rule
		calls         int
		rejected      bool
	}{
		{"unconditional", C.TypeTun, []adapter.Rule{sniff, reject}, 0, false},
		{"conditional hit", C.TypeTun, []adapter.Rule{rule("sniff", "/app"), reject}, 1, false},
		{"conditional miss", C.TypeTun, []adapter.Rule{rule("sniff", "/other"), reject}, 1, true},
		{"early reject", C.TypeTun, []adapter.Rule{reject, sniff}, 1, true},
		{"non tun", "mixed", []adapter.Rule{sniff}, 1, false},
		{"empty", C.TypeTun, nil, 1, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := metadata
			m.InboundType = tc.inbound
			r.rules, owner.calls, dns.reverse = tc.rules, 0, 0
			err := r.PreMatch(m)
			if (err != nil) != tc.rejected || R.IsRejected(err) != tc.rejected || owner.calls != tc.calls || dns.reverse != 1 {
				t.Fatalf("error=%v owner=%d reverse=%d", err, owner.calls, dns.reverse)
			}
		})
	}

	r.rules, owner.calls = []adapter.Rule{sniff, reject}, 0
	udp := metadata
	udp.Network = "udp"
	if err := r.PreMatch(udp); err != nil || owner.calls != 0 {
		t.Fatalf("UDP pre-match: error=%v owner=%d", err, owner.calls)
	}
	udp.ProcessInfo = &process.Info{ProcessPath: "/app", UserId: -1}
	if selected, _, _, _, err := r.matchRule(ctx, &udp, false, nil, nil); err != nil || selected != reject || owner.calls != 0 {
		t.Fatalf("leased UDP route: error=%v rule=%v owner=%d", err, selected, owner.calls)
	}

	fake := new(preMatchFake)
	r.dnsTransport = preMatchTransport{fake: fake}
	if err := r.PreMatch(metadata); err == nil || !strings.Contains(err.Error(), "missing fakeip record") || owner.calls != 0 {
		t.Fatalf("missing FakeIP: error=%v owner=%d", err, owner.calls)
	}
	fake.store.found = true
	legacy := metadata
	legacy.InboundOptions.DomainStrategy = option.DomainStrategy(C.DomainStrategyPreferIPv4)
	if err := r.PreMatch(legacy); !errors.Is(err, errPreMatchDNS) || dns.owner == nil || dns.owner.ProcessPath != "/app" || owner.calls != 1 {
		t.Fatalf("legacy DNS: error=%v info=%v owner=%d", err, dns.owner, owner.calls)
	}

	// Server-first SMTP bypasses actual I/O in actionSniff.
	r.dnsTransport, owner.calls = preMatchTransport{}, 0
	selected, _, _, _, err := r.matchRule(ctx, &metadata, false, nil, nil)
	if err != nil || selected != reject || owner.calls != 1 {
		t.Fatalf("final route: error=%v rule=%v owner=%d", err, selected, owner.calls)
	}
}
