package main_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

const (
	e2eTimeout       = 45 * time.Second
	e2eSecret        = "bench-secret-bench-secret-bench-secret"
	e2eSecretMode    = 0o600
	e2eExpectedSteps = 2
	e2eMaxLossPct    = 5.0
)

type stepOutput struct {
	Label            string  `json:"label"`
	Viewers          int     `json:"viewers"`
	Paced            bool    `json:"paced"`
	ViewersPerCamera int     `json:"viewers_per_camera"`
	PacketsPerSecond float64 `json:"packets_per_second"`
	MegabitPerSecond float64 `json:"megabit_per_second"`
	LossPercent      float64 `json:"loss_percent"`
	DelayP50         float64 `json:"delay_p50_ms"`
	DelayP99         float64 `json:"delay_p99_ms"`
	SendErrors       uint64  `json:"send_errors"`
	ReceiveBuffer    int     `json:"relay_receive_buffer_bytes"`
}

func runfilePath(t *testing.T, envVar string) string {
	t.Helper()

	rel := os.Getenv(envVar)
	require.NotEmpty(t, rel, "missing runfile env %s", envVar)

	return filepath.Join(os.Getenv("TEST_SRCDIR"), os.Getenv("TEST_WORKSPACE"), rel)
}

func hostIPv4(t *testing.T) netip.Addr {
	t.Helper()

	addrs, err := net.InterfaceAddrs()
	require.NoError(t, err)

	for _, addr := range addrs {
		prefix, parseErr := netip.ParsePrefix(addr.String())
		if parseErr == nil && prefix.Addr().Is4() && prefix.Addr().IsGlobalUnicast() {
			return prefix.Addr()
		}
	}

	require.FailNow(t, "test host has no non-loopback IPv4 address")

	return netip.Addr{}
}

func waitForRelayLog(t *testing.T, scanner *bufio.Scanner, wantMsg string) {
	t.Helper()

	for scanner.Scan() {
		var rec map[string]any
		require.NoError(t, json.Unmarshal(scanner.Bytes(), &rec), scanner.Text())

		if rec["msg"] == wantMsg {
			return
		}
	}

	require.FailNow(t, "relay exited before logging "+wantMsg)
}

func httpStatus(t *testing.T, ctx context.Context, url string) int {
	t.Helper()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, http.NoBody)
	require.NoError(t, err)

	resp, err := http.DefaultClient.Do(req)
	require.NoError(t, err)
	defer func() { _ = resp.Body.Close() }()

	_, err = io.Copy(io.Discard, resp.Body)
	require.NoError(t, err)

	return resp.StatusCode
}

// TestBenchDrivesLiveRelay runs the shipped turnbench binary end-to-end against
// the shipped turn-relay binary over real UDP TURN and HTTP status endpoints.
func TestBenchDrivesLiveRelay(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), e2eTimeout)
	defer cancel()

	relayBin := runfilePath(t, "TURN_RELAY_BINARY")
	benchBin := runfilePath(t, "TURNBENCH_BINARY")

	secretFile := filepath.Join(t.TempDir(), "shared-secret")
	require.NoError(t, os.WriteFile(secretFile, []byte(e2eSecret), e2eSecretMode))

	host := hostIPv4(t)
	statusBase := "http://" + net.JoinHostPort(host.String(), "9478")

	relay := exec.CommandContext(ctx, relayBin)
	relay.Env = []string{
		"TURN_RELAY_REALM=turn.example.com",
		"TURN_RELAY_SHARED_SECRET_FILE=" + secretFile,
		// The host is the media pod, so the relay needs another address.
		"TURN_RELAY_ADDRESS=127.0.0.1",
		"TURN_RELAY_MEDIA_HOST=" + host.String(),
		"TURN_RELAY_MEDIA_PORT_MIN=30000",
		"TURN_RELAY_MEDIA_PORT_MAX=30099",
		"TURN_RELAY_STATUS_ADDRESS=" + net.JoinHostPort(host.String(), "9478"),
	}

	relayOut, err := relay.StdoutPipe()
	require.NoError(t, err)
	require.NoError(t, relay.Start())

	t.Cleanup(func() {
		if relay.Process != nil {
			_ = relay.Process.Signal(syscall.SIGTERM)
		}
	})

	scanner := bufio.NewScanner(relayOut)
	waitForRelayLog(t, scanner, "relay started")
	waitForRelayLog(t, scanner, "media pods changed")

	require.Equal(t, http.StatusOK, httpStatus(t, ctx, statusBase+"/healthz"))
	require.Equal(t, http.StatusOK, httpStatus(t, ctx, statusBase+"/readyz"))

	bench := exec.CommandContext(ctx, benchBin,
		"-server", net.JoinHostPort(host.String(), "3478"),
		"-status", statusBase+"/status",
		"-media", host.String(),
		"-media-ports", "30000-30099",
		"-label", "smoke",
		"-steps", "1,2",
		"-settle", "2s",
		"-duration", "1s",
		"-keyframe", "20",
		"-frame", "5",
		"-fps", "10",
		"-size", "128",
		"-pace",
	)
	bench.Env = append(os.Environ(), "TURN_SECRET="+e2eSecret)

	var stdout, stderr bytes.Buffer
	bench.Stdout = &stdout
	bench.Stderr = &stderr

	require.NoError(t, bench.Run(), "turnbench stderr: %s", stderr.String())
	t.Logf("turnbench output:\n%s", stdout.String())

	lines := strings.Split(strings.TrimSpace(stdout.String()), "\n")
	require.Len(t, lines, e2eExpectedSteps)

	for i, line := range lines {
		var step stepOutput
		require.NoError(t, json.Unmarshal([]byte(line), &step), line)
		require.Equal(t, "smoke", step.Label)
		require.Equal(t, i+1, step.Viewers)
		require.True(t, step.Paced)
		require.Equal(t, 1, step.ViewersPerCamera)
		require.Positive(t, step.PacketsPerSecond)
		require.Less(t, step.LossPercent, e2eMaxLossPct)
		require.Positive(t, step.DelayP50)
		require.GreaterOrEqual(t, step.DelayP99, step.DelayP50)
		require.Zero(t, step.SendErrors)
		require.Positive(t, step.ReceiveBuffer)
	}

	// The removed -front alias must be rejected by the CLI flag parser.
	bad := exec.CommandContext(ctx, benchBin,
		"-front", net.JoinHostPort(host.String(), "3478"),
		"-media", host.String(),
	)

	badOut, badErr := bad.CombinedOutput()
	require.Error(t, badErr)
	require.Contains(t, string(badOut), "flag provided but not defined: -front")

	require.NoError(t, relay.Process.Signal(syscall.SIGTERM))

	_, err = io.Copy(io.Discard, relayOut)
	require.NoError(t, err)
	require.NoError(t, relay.Wait())
}
