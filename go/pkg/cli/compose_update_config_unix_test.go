//go:build linux || darwin

package cli

import (
	"errors"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"syscall"
	"testing"
)

const interruptedCopyChildEnv = "SERVICERADAR_TEST_INTERRUPTED_COPY_CHILD"

// The file-size limit is process-wide, so the scenario runs in a child process.
func TestMoveLegacySecretRetriesAfterInterruptedCrossDeviceCopy(t *testing.T) {
	if os.Getenv(interruptedCopyChildEnv) == "" {
		cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^"+t.Name()+"$", "-test.v")
		cmd.Env = append(os.Environ(), interruptedCopyChildEnv+"=1")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("interrupted copy scenario failed: %v\n%s", err, out)
		}
		return
	}

	const secret = "synthetic-legacy-secret-longer-than-the-limit"
	root := t.TempDir()
	src := filepath.Join(root, "certs-jwt-secret")
	dest := filepath.Join(root, "auth", "jwt-secret")
	if err := os.WriteFile(src, []byte(secret), 0o600); err != nil {
		t.Fatal(err)
	}
	crossDevice := func(oldPath, newPath string) error {
		return &os.LinkError{Op: "rename", Old: oldPath, New: newPath, Err: syscall.EXDEV}
	}

	signal.Ignore(syscall.SIGXFSZ)
	var limit syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_FSIZE, &limit); err != nil {
		t.Fatal(err)
	}
	interrupted := syscall.Rlimit{Cur: 16, Max: limit.Max}
	if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &interrupted); err != nil {
		t.Fatal(err)
	}
	moveErr := moveLegacySecret(src, dest, crossDevice)
	if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &limit); err != nil {
		t.Fatal(err)
	}

	if !errors.Is(moveErr, syscall.EFBIG) {
		t.Fatalf("error = %v, want the interrupted write", moveErr)
	}
	if raw, err := os.ReadFile(src); err != nil || string(raw) != secret {
		t.Fatalf("legacy secret was not preserved: %q, %v", raw, err)
	}
	if _, err := os.Stat(dest); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("interrupted copy left a destination, stat err=%v", err)
	}

	if err := moveLegacySecret(src, dest, crossDevice); err != nil {
		t.Fatalf("retry failed: %v", err)
	}
	if raw, err := os.ReadFile(dest); err != nil || string(raw) != secret {
		t.Fatalf("retried destination = %q, %v", raw, err)
	}
	if _, err := os.Stat(src); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("legacy source remains after migration, stat err=%v", err)
	}
}
