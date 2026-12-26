//go:build windows

package winacl

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"testing"

	"golang.org/x/sys/windows"
)

// These tests change owners and access lists, so they need an elevated prompt.

const (
	usersSID    = "*S-1-5-32-545"
	system      = "SY"
	admins      = "BA"
	users       = "BU"
	ownerRights = "OW"
)

var trusteePattern = regexp.MustCompile(`;;;([^)]+)\)`)

func command(t *testing.T, name string, args ...string) {
	t.Helper()

	if out, err := exec.CommandContext(t.Context(), name, args...).CombinedOutput(); err != nil {
		t.Fatalf("%s %v: %v\n%s", name, args, err, out)
	}
}

// trustees lists the accounts path's access list names, in SDDL short form.
func trustees(t *testing.T, path string) []string {
	t.Helper()

	access, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		t.Fatalf("read access list of %s: %v", path, err)
	}

	var names []string
	for _, match := range trusteePattern.FindAllStringSubmatch(access.String(), -1) {
		names = append(names, match[1])
	}
	slices.Sort(names)

	return slices.Compact(names)
}

func requireTrustees(t *testing.T, path string, want ...string) {
	t.Helper()

	slices.Sort(want)
	if got := trustees(t, path); !slices.Equal(got, want) {
		t.Fatalf("%s grants access to %v, want %v", path, got, want)
	}
}

func writeFile(t *testing.T, path string) {
	t.Helper()

	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
}

// openTree returns a directory that Users can fully access, holding one file.
func openTree(t *testing.T) (string, string) {
	t.Helper()

	root := filepath.Join(t.TempDir(), "ServiceRadar")
	file := filepath.Join(root, "config", "certs", "component-key.pem")
	writeFile(t, file)
	command(t, "icacls", root, "/grant", usersSID+":(OI)(CI)F")

	if !slices.Contains(trustees(t, file), users) {
		t.Fatal("fixture file does not inherit the Users entry")
	}

	return root, file
}

func TestRestrictTreeRemovesOtherAccessFromExistingEntries(t *testing.T) {
	root, file := openTree(t)

	// Neither an entry's own grant nor a blocked inheritance may survive.
	granted := filepath.Join(root, "logs", "agent.log")
	writeFile(t, granted)
	command(t, "icacls", granted, "/inheritance:d")
	command(t, "icacls", granted, "/grant", usersSID+":R")

	if err := RestrictTree(root); err != nil {
		t.Fatal(err)
	}

	for _, path := range []string{root, filepath.Dir(file), file, granted} {
		requireTrustees(t, path, system, admins)
	}

	later := filepath.Join(root, "config", "agent.json")
	writeFile(t, later)
	requireTrustees(t, later, system, admins)
}

func TestRestrictTreeCreatesMissingRoot(t *testing.T) {
	root := filepath.Join(t.TempDir(), "ServiceRadar")

	if err := RestrictTree(root); err != nil {
		t.Fatal(err)
	}

	requireTrustees(t, root, system, admins)
}

func TestRestrictTreeDoesNotFollowLinks(t *testing.T) {
	root, _ := openTree(t)
	outside, outsideFile := openTree(t)
	link := filepath.Join(root, "link")
	command(t, "cmd", "/c", "mklink", "/J", link, outside)

	if err := RestrictTree(root); err != nil {
		t.Fatal(err)
	}

	if !slices.Contains(trustees(t, outsideFile), users) {
		t.Fatal("a file outside the tree was changed through a link")
	}

	if err := RestrictTree(link); !errors.Is(err, ErrNotDirectory) {
		t.Fatalf("RestrictTree on a link = %v, want ErrNotDirectory", err)
	}
}

func TestReadAdminFileRefusesOtherOwnersAfterRestrictTree(t *testing.T) {
	root, file := openTree(t)
	foreign := filepath.Join(root, "config", "addons.local.json")
	writeFile(t, foreign)
	command(t, "icacls", file, "/setowner", "*S-1-5-32-544")
	command(t, "icacls", foreign, "/setowner", usersSID)

	if err := RestrictTree(root); err != nil {
		t.Fatal(err)
	}

	requireTrustees(t, foreign, system, admins, ownerRights)

	if _, err := ReadAdminFile(foreign); !errors.Is(err, ErrUntrustedOwner) {
		t.Fatalf("reading a file owned by Users = %v, want ErrUntrustedOwner", err)
	}
	if data, err := ReadAdminFile(file); err != nil || string(data) != "{}" {
		t.Fatalf("reading a file owned by Administrators = %q, %v", data, err)
	}
	if _, err := ReadAdminFile(filepath.Join(root, "absent.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("reading a missing file = %v, want ErrNotExist", err)
	}
}

func TestEnsureTreeKeepsGrantsBelowARestrictedRoot(t *testing.T) {
	root, file := openTree(t)

	if err := EnsureTree(root); err != nil {
		t.Fatal(err)
	}
	requireTrustees(t, file, system, admins)

	command(t, "icacls", file, "/grant", usersSID+":R")
	if err := EnsureTree(root); err != nil {
		t.Fatal(err)
	}
	requireTrustees(t, file, system, admins, users)
}

func TestRestrictFileIgnoresDirectoryAccess(t *testing.T) {
	_, file := openTree(t)

	if err := RestrictFile(file); err != nil {
		t.Fatal(err)
	}

	requireTrustees(t, file, system, admins)
}
