//go:build !windows && !linux

package main

import (
	"os"
	"os/exec"
)

func configureChild(_ *exec.Cmd) {}
func initChildJob() error        { return nil }

func interruptProcess(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	_ = cmd.Process.Signal(os.Interrupt)
}
