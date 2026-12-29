//go:build linux && !android

package processowner

import (
	"net"
	"os"
	"strconv"
	"syscall"
	"testing"
)

func TestResolveUDP(t *testing.T) {
	if os.Getuid() == 0 || os.Getuid() != os.Geteuid() {
		if _, err := Resolve(1, 0, 0); err == nil {
			t.Fatal("unsafe credentials accepted")
		}
		return
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	raw, err := conn.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var stat syscall.Stat_t
	var fd uint32
	var statErr error
	if err := raw.Control(func(n uintptr) {
		fd = uint32(n)
		statErr = syscall.Fstat(int(n), &stat)
	}); err != nil || statErr != nil {
		t.Fatal(err, statErr)
	}
	inode := uint32(stat.Ino)
	path, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	expected := Process{uint32(os.Getpid()), fd, path}
	for _, hint := range []Process{{}, expected} {
		got, err := Resolve(inode, hint.PID, hint.FD)
		if err != nil || got != expected {
			t.Fatalf("got %+v, %v, want %+v", got, err, expected)
		}
	}
	for _, args := range [][3]uint32{{0, 0, 0}, {inode, 0, 1}, {inode + 1, expected.PID, fd}, {inode, expected.PID, ^uint32(0)}} {
		if _, err := Resolve(args[0], args[1], args[2]); err == nil {
			t.Fatalf("accepted %v", args)
		}
	}
	if err := conn.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := Resolve(inode, expected.PID, fd); err == nil {
		t.Fatal("accepted closed socket")
	}
}

func TestResolveSharedSocket(t *testing.T) {
	root := t.TempDir()
	uid := uint32(os.Getuid())
	const target = "socket:[123]"
	add := func(pid int, name string) string {
		dir := root + "/" + strconv.Itoa(pid)
		if err := os.MkdirAll(dir+"/fd", 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, dir+"/fd/0"); err != nil {
			t.Fatal(err)
		}
		path := root + "/" + name
		if err := os.WriteFile(path, nil, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(path, dir+"/exe"); err != nil {
			t.Fatal(err)
		}
		return path
	}
	path := add(1, "a")
	add(2, "a")
	if got, err := resolve(root, uid, target, 0, 0); err != nil || got.Path != path {
		t.Fatal(got, err)
	}
	add(3, "b")
	if _, err := resolve(root, uid, target, 0, 0); err == nil {
		t.Fatal("ambiguous owner")
	}
	if got, err := resolve(root, uid, target, 1, 0); err != nil || got != (Process{1, 0, path}) {
		t.Fatal(got, err)
	}
	if _, err := resolve(root, uid+1, target, 1, 0); err == nil {
		t.Fatal("wrong uid")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if _, err := resolve(root, uid, target, 1, 0); err == nil {
		t.Fatal("missing executable")
	}
	add(4, "c (deleted)")
	if _, err := resolve(root, uid, target, 4, 0); err == nil {
		t.Fatal("deleted executable")
	}
}
