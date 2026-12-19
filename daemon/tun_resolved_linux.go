//go:build linux

package main

import (
	"errors"
	"fmt"

	"golang.org/x/sys/unix"
)

// systemd creates RuntimeDirectory=systemd/resolve for User=systemd-resolve.
// Derive the selector from the runtime directory, without an NSS lookup
// (which can itself require network or DNS). Never follow a link, trust an
// unprivileged ancestor, or use UID 0: the transport and resolver must differ.
func tunResolverUID() (uint32, error) {
	for _, path := range []string{"/run", "/run/systemd", "/run/systemd/resolve"} {
		var st unix.Stat_t
		if err := unix.Lstat(path, &st); err != nil {
			if errors.Is(err, unix.ENOENT) {
				return 0, nil
			}
			return 0, err
		}
		resolver := path == "/run/systemd/resolve"
		if !validResolverDir(st.Mode, st.Uid, resolver) {
			return 0, fmt.Errorf("TUN: cannot verify systemd-resolved runtime ownership at %s", path)
		}
		if resolver {
			return st.Uid, nil
		}
	}
	return 0, nil
}

func validResolverDir(mode, uid uint32, resolver bool) bool {
	if mode&unix.S_IFMT != unix.S_IFDIR || mode&0022 != 0 {
		return false
	}
	if resolver {
		return uid != 0 && uid != 65534 && uid != ^uint32(0)
	}
	return uid == 0
}

// A more specific split domain can make resolved bind to its original NIC.
// A TUN lookup alone then falls through to main. Keep a terminal refusal
// behind each lookup, including while our table is still empty. Loopback
// continues to use the kernel's higher priority local rule.
func tunResolverRules(uid, mark uint32) []tunObject {
	if uid == 0 {
		return nil
	}
	var rules []tunObject
	for _, family := range []int{unix.AF_INET, unix.AF_INET6} {
		for _, port := range []uint16{53, 853} {
			var ports [4]byte
			tunEndian.PutUint16(ports[:], port)
			tunEndian.PutUint16(ports[2:], port)
			for _, action := range []int{unix.FR_ACT_TO_TBL, unix.FR_ACT_UNREACHABLE} {
				table := 0
				if action == unix.FR_ACT_TO_TBL {
					table = linuxTUNTable
				}
				r := tunRule(family, linuxTUNRuleStart, table, action, mark)
				r = tunSetAttr(r, unix.FRA_UID_RANGE, append(tunU32(uid), tunU32(uid)...))
				rules = append(rules, tunSetAttr(r, unix.FRA_DPORT_RANGE, ports[:]))
			}
		}
	}
	return rules
}
