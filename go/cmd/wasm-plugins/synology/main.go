//go:build tinygo

// Package main converts a single, host-filtered DSM list to service evidence.
// The module has no HTTP import, endpoint argument or credential interface.
package main

import (
	"encoding/json"
	"unsafe"
)

//go:wasmimport env dsm_package_list
func list(ptr, capacity uint32) int32

//go:wasmimport env emit_inventory_batch
func emit(ptr, size uint32) int32

//go:wasmimport env submit_result
func submit(ptr, size uint32) int32

func pointer(data []byte) uint32 {
	return uint32(uintptr(unsafe.Pointer(&data[0])))
}

type pkg struct {
	ID      string `json:"id"`
	Version string `json:"version"`
	Status  string `json:"status"`
}

type observation struct {
	ServiceID string `json:"service_id"`
	Version   string `json:"version,omitempty"`
	State     string `json:"state"`
}

func state(status string) string {
	switch status {
	case "running":
		return "running"
	case "stop":
		return "stopped"
	case "start_failed":
		return "start_failed"
	default:
		return "unknown"
	}
}

func collect() string {
	buf := make([]byte, 128*1024)
	n := list(pointer(buf), uint32(len(buf)))
	switch n {
	case -2:
		return "DSM package access denied or grant expired"
	case -3:
		return "DSM package list exceeds the supported size"
	case -4:
		return "DSM package API or version unavailable"
	}
	var rows []pkg
	if n <= 0 || int(n) > len(buf) || json.Unmarshal(buf[:n], &rows) != nil || len(rows) == 0 {
		return "DSM package observations unavailable"
	}
	items := make([]observation, 0, len(rows))
	for _, row := range rows {
		items = append(items, observation{ServiceID: row.ID, Version: row.Version, State: state(row.Status)})
	}
	batch, err := json.Marshal(items)
	if err != nil || emit(pointer(batch), uint32(len(batch))) != 0 {
		return "DSM package observations were not accepted"
	}
	return ""
}

//export run_check
func run_check() {
	status, summary := "OK", "Visible DSM package observations accepted"
	if reason := collect(); reason != "" {
		status, summary = "UNKNOWN", reason
	}
	// Only report collection success. A stopped package is not a failed check.
	result := []byte(`{"schema_version":1,"status":"` + status + `","summary":"` + summary + `"}`)
	submit(pointer(result), uint32(len(result)))
}

func main() {}
