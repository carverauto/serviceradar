package main

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/internal/turnclient"
)

const (
	failAfter  = 30 * time.Second // bounds a failing test only
	testSecret = "test-test-test-test-test-test-test"
)

// awaitLog reads the relay's log up to a message and returns that record.
func awaitLog(t *testing.T, log *bufio.Scanner, message string) map[string]any {
	t.Helper()

	for log.Scan() {
		var record map[string]any

		require.NoError(t, json.Unmarshal(log.Bytes(), &record), log.Text())

		if record["msg"] == message {
			return record
		}
	}

	require.FailNow(t, "relay ended before it logged "+message)

	return nil
}

// ownAddress is the address the relay finds for itself.
func ownAddress(t *testing.T) netip.Addr {
	t.Helper()

	addrs, err := net.InterfaceAddrs()
	require.NoError(t, err)

	for _, addr := range addrs {
		if prefix, err := netip.ParsePrefix(addr.String()); err == nil && prefix.Addr().Is4() && prefix.Addr().IsGlobalUnicast() {
			return prefix.Addr()
		}
	}

	require.FailNow(t, "the test host has no IPv4 address besides loopback")

	return netip.Addr{}
}

// startRelay runs the shipped binary with one media host and returns its log.
func startRelay(ctx context.Context, t *testing.T, mediaHost netip.Addr, env ...string) (*exec.Cmd, io.Reader) {
	t.Helper()

	binary := filepath.Join(os.Getenv("TEST_SRCDIR"), os.Getenv("TEST_WORKSPACE"), os.Getenv("TURN_RELAY_BINARY"))

	secretFile := filepath.Join(t.TempDir(), "shared-secret")
	require.NoError(t, os.WriteFile(secretFile, []byte(testSecret), 0o600))

	relay := exec.CommandContext(ctx, binary)
	relay.Env = append([]string{
		"TURN_RELAY_REALM=turn.example.com",
		"TURN_RELAY_SHARED_SECRET_FILE=" + secretFile,
		"TURN_RELAY_MEDIA_HOST=" + mediaHost.String(),
		"TURN_RELAY_MEDIA_PORT_MIN=30000",
		"TURN_RELAY_MEDIA_PORT_MAX=30099",
	}, env...)
	stdout, err := relay.StdoutPipe()
	require.NoError(t, err)
	require.NoError(t, relay.Start())

	return relay, stdout
}

func stopRelay(t *testing.T, relay *exec.Cmd, stdout io.Reader) {
	t.Helper()

	require.NoError(t, relay.Process.Signal(syscall.SIGTERM))

	_, err := io.Copy(io.Discard, stdout)
	require.NoError(t, err)
	require.NoError(t, relay.Wait(), "SIGTERM ends the relay without an error")
}

// The relay finds its own address, and does not relay to itself when DNS names
// it as the media pod.
func TestBinaryRefusesItselfAsMediaPod(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), failAfter)
	defer cancel()

	host := ownAddress(t)
	relay, stdout := startRelay(ctx, t, host)
	log := bufio.NewScanner(stdout)

	require.Equal(t, host.String(), awaitLog(t, log, "relay started")["relay_address"])
	awaitLog(t, log, "media pods cannot be resolved, keeping the last known set")
	stopRelay(t, relay, stdout)
}

// The shipped binary, its environment contract and its real resolver. The test
// host is the media pod, so the relay uses loopback.
func TestBinaryRelaysAndStops(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), failAfter)
	defer cancel()

	host := ownAddress(t)
	relay, stdout := startRelay(ctx, t, host, "TURN_RELAY_ADDRESS=127.0.0.1")
	awaitLog(t, bufio.NewScanner(stdout), "media pods changed")

	listen := func(port int) *net.UDPConn {
		conn, err := new(net.ListenConfig).ListenPacket(ctx, "udp4", net.JoinHostPort(host.String(), strconv.Itoa(port)))
		require.NoError(t, err)
		t.Cleanup(func() { _ = conn.Close() })

		udp, ok := conn.(*net.UDPConn)
		require.True(t, ok)

		return udp
	}
	media := listen(30000)

	username := fmt.Sprintf("%d:viewer", time.Now().Add(time.Hour).Unix())
	mac := hmac.New(sha1.New, []byte(testSecret))
	mac.Write([]byte(username))

	played := make(chan string, 1)
	viewer := turnclient.New(listen(0), net.UDPAddrFromAddrPort(netip.AddrPortFrom(host, 3478)), turnclient.Config{
		Username: username, Password: base64.StdEncoding.EncodeToString(mac.Sum(nil)),
		OnData: func(payload []byte) { played <- string(payload) },
	})

	relayed, err := viewer.Allocate(ctx)
	require.NoError(t, err)
	require.NoError(t, viewer.Bind(ctx, 0x4001, netip.AddrPortFrom(host, 30000)))

	_, err = media.WriteToUDPAddrPort([]byte("frame"), relayed)
	require.NoError(t, err)

	select {
	case payload := <-played:
		require.Equal(t, "frame", payload)
	case <-ctx.Done():
		require.FailNow(t, "no media")
	}

	stopRelay(t, relay, stdout)
}
