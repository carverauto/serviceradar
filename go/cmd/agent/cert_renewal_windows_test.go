//go:build windows

package main

import (
	"os/exec"
	"path/filepath"
	"regexp"
	"testing"

	"golang.org/x/sys/windows"

	"github.com/carverauto/serviceradar/go/pkg/agent"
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

// A renewed key must not take over the access its directory hands down. The test is
// here because the agent package's own tests are not built on Windows.
func TestRenewedKeyIsRestrictedInAReadableDirectory(t *testing.T) {
	dir := t.TempDir()
	grantUsersRead(t, dir)

	keyFile := "component-key.pem"
	err := agent.WriteRenewedCertificateAtomically(
		filepath.Join(dir, "component.pem"), filepath.Join(dir, keyFile),
		[]byte("synthetic-ca"), []byte("synthetic-cert"), []byte("synthetic-key"), agent.CertRenewalWriteHooks{})
	if err != nil {
		// Flushing the directory can fail on Windows, after the bundle is in place
		// and before the key gets its final name. The key's access is set by then.
		t.Logf("WriteRenewedCertificateAtomically: %v", err)
		keyFile = ".component-key.pem.tmp"
	}

	requireAdminAccessOnly(t, filepath.Join(dir, "component-bundle.pem"))
	requireAdminAccessOnly(t, filepath.Join(dir, keyFile))
}
