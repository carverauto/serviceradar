//go:build !linux

package agent

import (
	"context"
	"fmt"
	"io"
	"os/exec"
)

func configureManagedCertificateUpdaterCancel(_ *exec.Cmd) {}

func RunManagedCertificateUpdater(_ context.Context, _ string, _ io.Reader, _ io.Writer) error {
	return fmt.Errorf("%w: service installation currently requires Linux systemd", errManagedCertificates)
}

// managedLocalNATSConfigured is always false off Linux: the managed local
// NATS supervisor only runs on Linux hosts.
func managedLocalNATSConfigured() bool { return false }

func (p *PushLoop) managedLocalNATSLoop(_ context.Context) {}
