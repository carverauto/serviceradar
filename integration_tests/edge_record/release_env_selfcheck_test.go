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

package verticalslice

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
	"time"
)

func TestCoreProvidesSnapshotAndLeaseConnection(t *testing.T) {
	// Capture the environment the Core release actually receives. Its NATS
	// connection provisions the writer's snapshot and block lease buckets.
	cfg := CoreEnvConfig{
		NATSURL:       "nats://broker.example.org:4222",
		NATSCredsFile: "synthetic.creds",
	}
	env := mergedEnv(cfg.Env(), nil)
	for _, setting := range []string{
		"NATS_ENABLED=true",
		"NATS_URL=" + cfg.NATSURL,
		"NATS_CREDS_FILE=" + cfg.NATSCredsFile,
		"TELEMETRY_WRITER_ENABLED=true",
		"EVENT_WRITER_ENABLED=false",
	} {
		if !slices.Contains(env, setting) {
			t.Errorf("Core release missing %s", setting)
		}
	}
}

func TestWriterWaitsForSnapshotReadiness(t *testing.T) {
	var attempts atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/readyz" {
			t.Errorf("unexpected readiness request %s %s", r.Method, r.URL.Path)
		}
		if attempts.Add(1) == 1 {
			http.Error(w, "snapshots_unready", http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()
	writer := TelemetryWriterProcess{HealthURL: server.URL + "/readyz"}
	if err := writer.waitReady(t.Context(), 5*time.Second); err != nil {
		t.Fatalf("waitReady: %v", err)
	}
	if attempts.Load() != 2 {
		t.Fatalf("expected an unready response and one retry, got %d probes", attempts.Load())
	}
}

func TestReleaseWaitHealthyRespectsContext(t *testing.T) {
	seen := make(chan struct{}, 1)
	server := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		select {
		case seen <- struct{}{}:
		default:
		}
		<-r.Context().Done()
	}))
	defer server.Close()

	ctx, cancel := context.WithCancel(t.Context())
	go func() {
		<-seen
		cancel()
	}()

	proc := ReleaseProcess{Name: "fake_release", HealthURL: server.URL + "/health"}
	err := proc.waitHealthy(ctx, 5*time.Second)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("waitHealthy err = %v, want context.Canceled", err)
	}
}

func TestReleaseRPCRespectsTimeoutAndContext(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	script := `#!/bin/sh
if [ "$1" = "rpc" ] && [ "$2" = "hang" ]; then
  exec sleep 60
fi
echo "rpc-ok"
`
	if err := os.WriteFile(filepath.Join(binDir, "fake_release"), []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	proc := &ReleaseProcess{Name: "fake_release", RootDir: dir}
	out, err := proc.RPC(t.Context(), "ok", 5*time.Second)
	if err != nil || out != "rpc-ok" {
		t.Fatalf("RPC ok = (%q, %v), want (rpc-ok, nil)", out, err)
	}

	if _, err := proc.RPC(t.Context(), "hang", 150*time.Millisecond); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("RPC hang timeout err = %v, want context.DeadlineExceeded", err)
	}

	canceled, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := proc.RPC(canceled, "hang", 5*time.Second); !errors.Is(err, context.Canceled) {
		t.Fatalf("RPC canceled err = %v, want context.Canceled", err)
	}
}

func TestReleaseStopRunsIndependentCleanupAndBoundsStalledStop(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()

	t.Run("GracefulStopAfterStartContextCanceled", func(t *testing.T) {
		dir := t.TempDir()
		extractDir := filepath.Join(dir, "release")
		if err := os.MkdirAll(filepath.Join(extractDir, "bin"), 0o755); err != nil {
			t.Fatal(err)
		}
		pidFile := filepath.Join(dir, "release.pid")
		stoppedFile := filepath.Join(dir, "stopped")
		readyServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			if _, err := os.Stat(pidFile); err != nil {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			w.WriteHeader(http.StatusOK)
		}))
		defer readyServer.Close()

		script := "#!/bin/sh\n" +
			"case \"$1\" in\n" +
			"  start)\n" +
			"    echo $$ > \"" + pidFile + ".tmp\"\n" +
			"    mv \"" + pidFile + ".tmp\" \"" + pidFile + "\"\n" +
			"    exec sleep 60\n" +
			"    ;;\n" +
			"  stop)\n" +
			"    touch \"" + stoppedFile + "\"\n" +
			"    kill -TERM \"$(cat \"" + pidFile + "\")\" 2>/dev/null || true\n" +
			"    ;;\n" +
			"esac\n"
		if err := os.WriteFile(filepath.Join(extractDir, "bin", "fake_release"), []byte(script), 0o700); err != nil {
			t.Fatal(err)
		}

		startCtx, cancel := context.WithCancel(t.Context())
		proc, err := StartExtractedRelease(startCtx, extractDir, "fake_release", dir, CoreEnvConfig{}, readyServer.URL, 5*time.Second)
		if err != nil {
			cancel()
			t.Fatalf("StartExtractedRelease: %v", err)
		}
		cancel()

		proc.Stop()
		if _, err := os.Stat(stoppedFile); err != nil {
			t.Fatalf("stop command did not run with an independent cleanup context: %v", err)
		}
	})

	t.Run("StalledStopFallsBackToKill", func(t *testing.T) {
		dir := t.TempDir()
		extractDir := filepath.Join(dir, "release")
		if err := os.MkdirAll(filepath.Join(extractDir, "bin"), 0o755); err != nil {
			t.Fatal(err)
		}
		script := "#!/bin/sh\nexec sleep 60\n"
		if err := os.WriteFile(filepath.Join(extractDir, "bin", "fake_release"), []byte(script), 0o700); err != nil {
			t.Fatal(err)
		}

		proc, err := StartExtractedRelease(t.Context(), extractDir, "fake_release", dir, CoreEnvConfig{}, server.URL, 5*time.Second)
		if err != nil {
			t.Fatalf("StartExtractedRelease: %v", err)
		}
		proc.Stop()
		select {
		case <-proc.exited:
		default:
			t.Fatal("Stop returned while process was still alive")
		}
	})
}
