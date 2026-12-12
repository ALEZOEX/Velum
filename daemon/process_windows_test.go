//go:build windows

package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

// Never put the test runner itself in the kill-on-close job. The daemon
// helper launches a real process without any post-Start attachment code.
func TestServiceJobInheritance(t *testing.T) {
	const role = "VELUM_TEST_JOB_ROLE"
	switch os.Getenv(role) {
	case "child":
		fmt.Println(os.Getpid())
		time.Sleep(30 * time.Second)
		return
	case "daemon":
		if err := initChildJob(); err != nil {
			t.Fatal(err)
		}
		if err := initChildJob(); err != nil {
			t.Fatal(err)
		}
		child := exec.Command(os.Args[0], "-test.run=^TestServiceJobInheritance$")
		child.Env = append(os.Environ(), role+"=child")
		child.Stdout = os.Stdout
		configureChild(child)
		if err := child.Run(); err != nil {
			t.Fatal(err)
		}
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	owner := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestServiceJobInheritance$")
	owner.Env = append(os.Environ(), role+"=daemon")
	out, err := owner.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err = owner.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if owner.ProcessState == nil {
			_ = owner.Process.Kill()
			_ = owner.Wait()
		}
	}()
	var pid uint32
	if _, err = fmt.Fscanln(out, &pid); err != nil || pid == 0 {
		t.Fatalf("no live child PID: %v", err)
	}
	handle, err := windows.OpenProcess(windows.SYNCHRONIZE|windows.PROCESS_TERMINATE, false, pid)
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(handle)
	defer windows.TerminateProcess(handle, 1)
	if state, e := windows.WaitForSingleObject(handle, 0); e != nil || state != uint32(windows.WAIT_TIMEOUT) {
		t.Fatalf("child died before parent: %v %v", state, e)
	}
	if err = owner.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = owner.Wait()
	if state, e := windows.WaitForSingleObject(handle, 5000); e != nil || state != windows.WAIT_OBJECT_0 {
		t.Fatalf("orphaned job member: %v %v", state, e)
	}
}
