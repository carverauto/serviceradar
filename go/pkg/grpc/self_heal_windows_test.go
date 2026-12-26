//go:build windows

package grpc

import (
	"os/exec"
	"path/filepath"
	"regexp"
	"testing"

	"golang.org/x/sys/windows"
)

var trusteePattern = regexp.MustCompile(`;;;([^)]+)\)`)

// grantUsersRead lets every local user read dir and what is created in it.
func grantUsersRead(t *testing.T, dir string) {
	t.Helper()

	out, err := exec.CommandContext(t.Context(), "icacls", dir, "/grant", "*S-1-5-32-545:(OI)(CI)R").CombinedOutput()
	if err != nil {
		t.Fatalf("icacls: %v\n%s", err, out)
	}
}

// requireAdminAccessOnly fails if path's access list names an account other than
// SYSTEM (SY) and Administrators (BA).
func requireAdminAccessOnly(t *testing.T, path string) {
	t.Helper()

	access, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		t.Fatalf("read access list of %s: %v", path, err)
	}

	entries := trusteePattern.FindAllStringSubmatch(access.String(), -1)
	if len(entries) == 0 {
		t.Fatalf("%s has no access list: %s", path, access)
	}
	for _, entry := range entries {
		if entry[1] != "SY" && entry[1] != "BA" {
			t.Errorf("%s grants access to %s: %s", path, entry[1], access)
		}
	}
}

// A key restored from the bundle must not take over the access its directory hands
// down.
func TestSelfHealedKeyIsRestrictedInAReadableDirectory(t *testing.T) {
	dir := t.TempDir()
	grantUsersRead(t, dir)
	cfg, _ := writeInterruptedRenewal(t, dir)

	if _, err := NewMTLSProvider(cfg, createTestLogger(t)); err != nil {
		// Flushing the directory can fail on Windows, after the key is in place.
		t.Logf("NewMTLSProvider: %v", err)
	}

	requireAdminAccessOnly(t, filepath.Join(dir, "component-key.pem"))
}
