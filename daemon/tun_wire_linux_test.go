//go:build linux

package main

import (
	"bytes"
	"errors"
	"testing"

	"github.com/sagernet/netlink/nl"
	"golang.org/x/sys/unix"
)

func dumpTestMessage(kind, flags uint16, data []byte) []byte {
	req := nl.NewNetlinkRequest(int(kind), 0)
	req.Seq, req.Pid, req.Flags = 1234, 17, flags
	req.AddRawData(data)
	return req.Serialize()
}

func TestTUNDumpBatch(t *testing.T) {
	const seq, pid = 1234, 17
	const multi = unix.NLM_F_MULTI
	kernel := &unix.SockaddrNetlink{}
	done := dumpTestMessage(unix.NLMSG_DONE, multi, tunU32(0))
	for _, response := range []uint16{unix.RTM_NEWRULE, unix.RTM_NEWROUTE} {
		record := []byte{unix.AF_INET6, 0, 0, 0, unix.RT_TABLE_MAIN, 0, 0, 1, 0, 0, 0, 0}
		entry := dumpTestMessage(response, multi, record)
		for _, tc := range []struct {
			data  []byte
			count int
			done  bool
		}{{entry, 1, false}, {done, 0, true}, {bytes.Join([][]byte{entry, entry, done}, nil), 2, true}} {
			buf := bytes.Clone(tc.data)
			got, complete, err := tunDumpBatch(buf, 0, kernel, seq, pid, response)
			clear(buf) // The next receive reuses the buffer.
			if err != nil || len(got) != tc.count || complete != tc.done {
				t.Fatalf("batch: %v, complete %v, err %v", got, complete, err)
			}
			for _, data := range got {
				if !bytes.Equal(data, record) {
					t.Fatal("netlink data changed on buffer reuse")
				}
			}
		}
	}
}

func TestTUNDumpBatchRefusesPartialResults(t *testing.T) {
	const seq, pid, response = 1234, 17, unix.RTM_NEWROUTE
	const multi = unix.NLM_F_MULTI
	kernel := &unix.SockaddrNetlink{}
	entry := dumpTestMessage(response, multi, make([]byte, 12))
	done := dumpTestMessage(unix.NLMSG_DONE, multi, tunU32(0))
	status := -int32(unix.EINTR)
	fail := tunU32(uint32(status))
	for _, tc := range []struct {
		name          string
		tail          []byte
		flags         int
		sender        unix.Sockaddr
		request, port uint32
	}{
		{"interrupted entry", dumpTestMessage(response, multi|unix.NLM_F_DUMP_INTR, make([]byte, 12)), 0, kernel, seq, pid},
		{"interrupted done", dumpTestMessage(unix.NLMSG_DONE, multi|unix.NLM_F_DUMP_INTR, tunU32(0)), 0, kernel, seq, pid},
		{"kernel error", dumpTestMessage(unix.NLMSG_ERROR, 0, fail), 0, kernel, seq, pid},
		{"error at done", dumpTestMessage(unix.NLMSG_DONE, multi, fail), 0, kernel, seq, pid},
		{"ack without done", dumpTestMessage(unix.NLMSG_ERROR, 0, tunU32(0)), 0, kernel, seq, pid},
		{"overrun", dumpTestMessage(unix.NLMSG_OVERRUN, multi, nil), 0, kernel, seq, pid},
		{"short record", dumpTestMessage(response, multi, make([]byte, 8)), 0, kernel, seq, pid},
		{"short done", dumpTestMessage(unix.NLMSG_DONE, multi, nil), 0, kernel, seq, pid},
		{"not multipart", dumpTestMessage(response, 0, make([]byte, 12)), 0, kernel, seq, pid},
		{"wrong type", dumpTestMessage(unix.RTM_NEWRULE, multi, make([]byte, 12)), 0, kernel, seq, pid},
		{"after done", append(bytes.Clone(done), entry...), 0, kernel, seq, pid},
		{"trailing bytes", []byte{1}, 0, kernel, seq, pid},
		{"truncated buffer", done, unix.MSG_TRUNC, kernel, seq, pid},
		{"foreign sender", done, 0, &unix.SockaddrNetlink{Pid: 99}, seq, pid},
		{"other request", done, 0, kernel, seq + 1, pid},
		{"other socket", done, 0, kernel, seq, pid + 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			data := append(bytes.Clone(entry), tc.tail...)
			results, complete, err := tunDumpBatch(data, tc.flags, tc.sender, tc.request, tc.port, response)
			if err == nil || complete || len(results) != 0 {
				t.Fatalf("published a partial dump: %v %v %v", results, complete, err)
			}
			if tc.name == "kernel error" && !errors.Is(err, unix.EINTR) {
				t.Fatal(err)
			}
		})
	}
}
