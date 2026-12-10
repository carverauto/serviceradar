package main

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

var errNoLiveAgentProcess = errors.New("no live serviceradar-agent process found")

func checkLiveAgentProcess(procRoot string, selfPID int) error {
	entries, err := os.ReadDir(procRoot)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || pid == selfPID {
			continue
		}
		pidDir := filepath.Join(procRoot, entry.Name())
		cmdline, err := os.ReadFile(filepath.Join(pidDir, "cmdline"))
		if err != nil || !isAgentCmdline(cmdline) {
			continue
		}
		if statBytes, err := os.ReadFile(filepath.Join(pidDir, "stat")); err == nil && isZombieProcStat(string(statBytes)) {
			continue
		}
		return nil
	}
	return errNoLiveAgentProcess
}

func isAgentCmdline(cmdline []byte) bool {
	parts := bytes.Split(cmdline, []byte{0})
	args := make([]string, 0, len(parts))
	for _, p := range parts {
		if len(p) > 0 {
			args = append(args, string(p))
		}
	}
	if len(args) == 0 {
		return false
	}
	base := filepath.Base(args[0])
	if base != "serviceradar-agent" && base != "serviceradar-agent-seed" && base != "agent" {
		return false
	}
	for _, arg := range args[1:] {
		if arg == "-healthcheck" || arg == "--healthcheck" || arg == "-version" || arg == "--version" {
			return false
		}
	}
	return true
}

func isZombieProcStat(stat string) bool {
	idx := strings.LastIndexByte(stat, ')')
	if idx < 0 || idx+1 >= len(stat) {
		return false
	}
	return strings.HasPrefix(strings.TrimLeft(stat[idx+1:], " "), "Z")
}
