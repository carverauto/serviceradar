//go:build !windows

// Package winacl limits the agent's files on Windows to SYSTEM and
// Administrators. Everywhere else it leaves access to file modes.
package winacl

import "os"

// RestrictTree does nothing: file modes protect the tree on this platform.
func RestrictTree(string) error { return nil }

// EnsureTree does nothing: file modes protect the tree on this platform.
func EnsureTree(string) error { return nil }

// RestrictFile does nothing: file modes protect the file on this platform.
func RestrictFile(string) error { return nil }

// ReadAdminFile reads path. File modes protect the file on this platform.
func ReadAdminFile(path string) ([]byte, error) { return os.ReadFile(path) }
