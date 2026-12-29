//go:build linux

package main

import (
	"context"
	"encoding/binary"
	"net/netip"
	"os"

	"github.com/sagernet/netlink/nl"
	"golang.org/x/sys/unix"
)

const dnsFilterNotice = "TUN: невозможно защитить DNS systemd-resolved. Проверьте поддержку nf_tables и таблиц с флагом owner в ядре Linux."

// Only this session's own TUN DNS addresses may receive non-loopback
// resolver traffic on standard DNS/DoT ports. No content from the user's
// profile is parsed as an nft command or executed by a privileged shell.
func dnsExpr(name string, fields ...[]byte) []byte {
	return dnsNest(unix.NFTA_LIST_ELEM, dnsName(unix.NFTA_EXPR_NAME, name), dnsNest(unix.NFTA_EXPR_DATA, fields...))
}

func dnsMatch(load []byte, op uint32, value []byte) []byte {
	return append(load, dnsExpr("cmp", dnsNumber(unix.NFTA_CMP_SREG, unix.NFT_REG_1),
		dnsNumber(unix.NFTA_CMP_OP, op), dnsNest(unix.NFTA_CMP_DATA, tunAttr(nil, unix.NFTA_DATA_VALUE, value)))...)
}

func dnsMeta(key, op uint32, value []byte) []byte {
	return dnsMatch(dnsExpr("meta", dnsNumber(unix.NFTA_META_DREG, unix.NFT_REG_1), dnsNumber(unix.NFTA_META_KEY, key)), op, value)
}

func dnsPayload(base, offset uint32, value []byte) []byte {
	return dnsMatch(dnsExpr("payload", dnsNumber(unix.NFTA_PAYLOAD_DREG, unix.NFT_REG_1),
		dnsNumber(unix.NFTA_PAYLOAD_BASE, base), dnsNumber(unix.NFTA_PAYLOAD_OFFSET, offset),
		dnsNumber(unix.NFTA_PAYLOAD_LEN, uint32(len(value)))), unix.NFT_CMP_EQ, value)
}

func dnsVerdict(code uint32) []byte {
	return dnsExpr("immediate", dnsNumber(unix.NFTA_IMMEDIATE_DREG, unix.NFT_REG_VERDICT),
		dnsNest(unix.NFTA_IMMEDIATE_DATA, dnsNest(unix.NFTA_DATA_VERDICT, dnsNumber(unix.NFTA_VERDICT_CODE, code))))
}

func (f *dnsFilter) rule(flags int, exprs ...[]byte) *nl.NetlinkRequest {
	return dnsNftMessage(unix.NFT_MSG_NEWRULE, unix.NLM_F_CREATE|flags,
		dnsName(unix.NFTA_RULE_TABLE, f.table), dnsName(unix.NFTA_RULE_CHAIN, "out"),
		dnsNest(unix.NFTA_RULE_EXPRESSIONS, exprs...))
}

// Create the chain with all four drops as one transaction, before creating
// velum0 can trigger a lookup. The independent guard has priority 10.
// Creating a table with EXCL is mandatory: never modify a foreign table.
func (f *dnsFilter) policy(uid uint32) []*nl.NetlinkRequest {
	const exclusive = unix.NLM_F_CREATE | unix.NLM_F_EXCL
	plan := []*nl.NetlinkRequest{
		dnsNftMessage(unix.NFT_MSG_NEWTABLE, exclusive, dnsName(unix.NFTA_TABLE_NAME, f.table),
			dnsNumber(unix.NFTA_TABLE_FLAGS, dnsTableOwnerFlag)),
		dnsNftMessage(unix.NFT_MSG_NEWCHAIN, exclusive, dnsName(unix.NFTA_CHAIN_TABLE, f.table),
			dnsName(unix.NFTA_CHAIN_NAME, "out"), dnsName(unix.NFTA_CHAIN_TYPE, "filter"),
			dnsNest(unix.NFTA_CHAIN_HOOK, dnsNumber(unix.NFTA_HOOK_HOOKNUM, unix.NF_INET_LOCAL_OUT),
				dnsNumber(unix.NFTA_HOOK_PRIORITY, 20)), dnsNumber(unix.NFTA_CHAIN_POLICY, 1)),
	}
	for _, proto := range []byte{unix.IPPROTO_TCP, unix.IPPROTO_UDP} {
		for _, port := range []uint16{53, 853} {
			plan = append(plan, f.rule(unix.NLM_F_APPEND,
				dnsMeta(unix.NFT_META_SKUID, unix.NFT_CMP_EQ, tunU32(uid)),
				dnsMeta(unix.NFT_META_OIFTYPE, unix.NFT_CMP_NEQ, tunEndian.AppendUint16(nil, unix.ARPHRD_LOOPBACK)),
				dnsMeta(unix.NFT_META_L4PROTO, unix.NFT_CMP_EQ, []byte{proto}),
				dnsPayload(unix.NFT_PAYLOAD_TRANSPORT_HEADER, 2, binary.BigEndian.AppendUint16(nil, port)),
				dnsVerdict(0))) // NF_DROP
		}
	}
	return plan
}

func (f *dnsFilter) permit(ctx context.Context, uid uint32, index int, servers []netip.Addr) error {
	if len(servers) == 0 || index <= 0 {
		return errDNSReceipt
	}
	var plan []*nl.NetlinkRequest
	for _, addr := range servers {
		if !addr.IsValid() || addr.Is4In6() || addr.Zone() != "" {
			return errDNSReceipt
		}
		family, offset := byte(unix.NFPROTO_IPV6), uint32(24)
		if addr.Is4() {
			family, offset = unix.NFPROTO_IPV4, 16
		}
		// Insert before the drops. NF_ACCEPT ends this chain only. No attached
		// hook of any other firewall owner can be skipped by this verdict.
		plan = append(plan, f.rule(0,
			dnsMeta(unix.NFT_META_SKUID, unix.NFT_CMP_EQ, tunU32(uid)),
			dnsMeta(unix.NFT_META_OIF, unix.NFT_CMP_EQ, tunU32(uint32(index))),
			dnsMeta(unix.NFT_META_NFPROTO, unix.NFT_CMP_EQ, []byte{family}),
			dnsPayload(unix.NFT_PAYLOAD_NETWORK_HEADER, offset, addr.AsSlice()), dnsVerdict(1)))
	}
	return f.apply(ctx, plan)
}

func newDNSFilter(ctx context.Context, uid uint32, session string) (*dnsFilter, error) {
	if uid == 0 || uid == 65534 || uid == ^uint32(0) || !guardHex(session, 32) {
		return nil, errDNSReceipt
	}
	fd, err := unix.Socket(unix.AF_NETLINK, unix.SOCK_RAW|unix.SOCK_CLOEXEC, unix.NETLINK_NETFILTER)
	if err != nil {
		return nil, err
	}
	f := &dnsFilter{file: os.NewFile(uintptr(fd), "resolver-output"), table: "velum_dns_" + session}
	established := false
	defer func() {
		if !established {
			f.file.Close()
		}
	}()
	if err = unix.Bind(fd, &unix.SockaddrNetlink{Family: unix.AF_NETLINK}); err != nil {
		return nil, err
	}
	addr, err := unix.Getsockname(fd)
	if err != nil {
		return nil, err
	}
	local, ok := addr.(*unix.SockaddrNetlink)
	if !ok || local.Pid == 0 {
		return nil, errDNSReceipt
	}
	f.port = local.Pid
	if err = f.apply(ctx, f.policy(uid)); err != nil {
		return nil, err
	}
	established = true
	return f, nil
}
