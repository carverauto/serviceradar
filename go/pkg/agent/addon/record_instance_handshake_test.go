/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package addon

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	goplugin "github.com/hashicorp/go-plugin"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
)

var errHandshakeInfoUnavailable = errors.New("info unavailable")

// handshakeAddonDirEnv turns the test binary into a record-relaying add-on
// whose Info blocks until the test releases it, so the test can change the
// add-on's assignment while the agent is still discovering capabilities.
const testReplacementRecordInstance = "0190f3b2-7c1e-7a5d-9b3e-000000000002"

const handshakeAddonDirEnv = "SERVICERADAR_TEST_HANDSHAKE_ADDON_DIR"

// handshakeAddonInfoEnv makes the helper add-on answer Info at once, either
// with no capabilities ("empty") or with an error ("fail").
const handshakeAddonInfoEnv = "SERVICERADAR_TEST_HANDSHAKE_ADDON_INFO"

type handshakeAddon struct{ dir string }

func (a handshakeAddon) Info(ctx context.Context) (coreaddon.Info, error) {
	switch os.Getenv(handshakeAddonInfoEnv) {
	case "empty":
		return coreaddon.Info{ID: "ref-addon", Version: "1.4.0"}, nil
	case "fail":
		return coreaddon.Info{}, errHandshakeInfoUnavailable
	}
	if err := os.WriteFile(filepath.Join(a.dir, "info-called"), nil, 0o600); err != nil {
		return coreaddon.Info{}, err
	}
	for {
		if _, err := os.Stat(filepath.Join(a.dir, "release")); err == nil {
			return coreaddon.Info{ID: "ref-addon", Version: "1.4.0", Capabilities: []string{coreaddon.CapabilityRecordRelayV1}}, nil
		}
		select {
		case <-ctx.Done():
			return coreaddon.Info{}, ctx.Err()
		case <-time.After(10 * time.Millisecond):
		}
	}
}

func (handshakeAddon) Configure(context.Context, []byte) (coreaddon.ConfigureResult, error) {
	return coreaddon.ConfigureResult{Accepted: true}, nil
}

func (handshakeAddon) Health(context.Context) (coreaddon.Health, error) {
	return coreaddon.Health{Status: coreaddon.HealthHealthy, Version: "1.4.0"}, nil
}

func serveHandshakeAddon(dir string) {
	goplugin.Serve(&goplugin.ServeConfig{
		HandshakeConfig: coreaddon.Handshake,
		Plugins:         coreaddon.ServerPluginSet(handshakeAddon{dir: dir}),
		GRPCServer:      goplugin.DefaultGRPCServer,
	})
}

func waitForFile(t *testing.T, path string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(path); err == nil {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("%s never appeared", path)
}

// An assignment that lands while a starting add-on is still answering Info,
// before it has said it serves record-relay:v1, reaches the record relay the
// agent starts once it has: the relay stamps the new instance, never the one
// the launch began with.
func TestRecordInstanceChangedDuringTheHandshakeReachesTheRelay(t *testing.T) {
	bin, err := os.Executable()
	if err != nil {
		t.Fatalf("test binary: %v", err)
	}
	dir := t.TempDir()
	t.Setenv(handshakeAddonDirEnv, dir)

	origins := make(chan RecordRelayOrigin, 4)
	cfg := testConfig(t)
	cfg.RecordRelayRunner = func(ctx context.Context, origin RecordRelayOrigin, _ coreaddon.RecordRelayClient) {
		origins <- origin
		<-ctx.Done()
	}
	mgr := NewManager(cfg)
	t.Cleanup(func() { stopManager(t, mgr) })

	spec := Spec{ID: "ref-addon", Version: "1.4.0", BinaryPath: bin, ConfigJSON: []byte("{}"), Capabilities: recordRelayApproval(),
		RecordInstance: "0190f3b2-7c1e-7a5d-9b3e-000000000001"}
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	waitForFile(t, filepath.Join(dir, "info-called"), 15*time.Second)

	spec.RecordInstance = testReplacementRecordInstance
	if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
		t.Fatalf("apply reassignment: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "release"), nil, 0o600); err != nil {
		t.Fatalf("release Info: %v", err)
	}

	select {
	case origin := <-origins:
		if origin.Instance != spec.RecordInstance {
			t.Fatalf("relay stamps instance %q, want %q", origin.Instance, spec.RecordInstance)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("record relay never started")
	}
}

// The record relay starts only for a process that itself advertises
// record-relay:v1. An approved add-on whose Info reports no capabilities, or
// fails, keeps running, but the assignment's approval never stands in for the
// process's advertisement: no record relay is opened, and record-relay:v1 is
// not reported as a capability, while the assignment's other capabilities
// still stand in for the advertisement as before.
func TestRecordRelayNeedsTheProcessToAdvertiseIt(t *testing.T) {
	bin, err := os.Executable()
	if err != nil {
		t.Fatalf("test binary: %v", err)
	}
	for _, outcome := range []string{"empty", "fail"} {
		t.Run(outcome, func(t *testing.T) {
			t.Setenv(handshakeAddonDirEnv, t.TempDir())
			t.Setenv(handshakeAddonInfoEnv, outcome)

			started := make(chan RecordRelayOrigin, 1)
			cfg := testConfig(t)
			cfg.RecordRelayRunner = func(ctx context.Context, origin RecordRelayOrigin, _ coreaddon.RecordRelayClient) {
				started <- origin
				<-ctx.Done()
			}
			mgr := NewManager(cfg)
			t.Cleanup(func() { stopManager(t, mgr) })

			spec := Spec{ID: "ref-addon", Version: "1.4.0", BinaryPath: bin, ConfigJSON: []byte("{}"),
				Capabilities:   []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityOtlpRelayV1},
				RecordInstance: "0190f3b2-7c1e-7a5d-9b3e-000000000001"}
			if err := mgr.Apply(context.Background(), []Spec{spec}); err != nil {
				t.Fatalf("apply: %v", err)
			}
			status := waitForState(t, mgr, "ref-addon", 15*time.Second)
			if statusHasCapability(status, coreaddon.CapabilityRecordRelayV1) ||
				!statusHasCapability(status, coreaddon.CapabilityOtlpRelayV1) {
				t.Fatalf("reported capabilities %v, want the assignment's list without %s",
					status.Capabilities, coreaddon.CapabilityRecordRelayV1)
			}

			select {
			case origin := <-started:
				t.Fatalf("record relay started for %+v although the process never advertised it", origin)
			case <-time.After(500 * time.Millisecond):
			}
		})
	}
}
