//go:build linux

package main

import (
	"os"
	"syscall"
)

func configureParentDeathSignal() {
	ppid := os.Getppid()
	_, _, _ = syscall.Syscall(syscall.SYS_PRCTL, 1, uintptr(syscall.SIGKILL), 0)
	if os.Getppid() != ppid {
		os.Exit(1)
	}
}
