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
	"net/http"
	"net/http/httptest"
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
	if err := writer.waitReady(5 * time.Second); err != nil {
		t.Fatalf("waitReady: %v", err)
	}
	if attempts.Load() != 2 {
		t.Fatalf("expected an unready response and one retry, got %d probes", attempts.Load())
	}
}
