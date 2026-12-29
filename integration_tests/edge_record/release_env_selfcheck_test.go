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
	"runtime"
	"slices"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/nats-io/nats.go/jetstream"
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

// Each fake release can block on its own FIFO with no writer. The shell
// blocks opening it, so cancellation terminates the only process involved.
func installFakeRelease(t *testing.T, binDir, script string) string {
	t.Helper()
	bin := filepath.Join(binDir, "fake_release")
	if err := syscall.Mkfifo(bin+".block", 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bin, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	return bin
}

func TestShardCommandsHonorTimeoutAndCallerCancellation(t *testing.T) {
	bin := installFakeRelease(t, t.TempDir(), "#!/bin/sh\nread -r _ < \"$0.block\"\n")
	if _, err := runShardCommand(t.Context(), 150*time.Millisecond, bin, nil, "clone"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("stalled clone: got %v, want deadline exceeded", err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := runShardCommand(ctx, shardDescribeTimeout, bin, nil); !errors.Is(err, context.Canceled) {
		t.Fatalf("canceled describe: got %v, want context canceled", err)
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
  read -r _ < "$0.block"
fi
echo "rpc-ok"
`
	installFakeRelease(t, binDir, script)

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
			"    read -r _ < \"$0.block\"\n" +
			"    ;;\n" +
			"  stop)\n" +
			"    touch \"" + stoppedFile + "\"\n" +
			"    kill -TERM \"$(cat \"" + pidFile + "\")\" 2>/dev/null || true\n" +
			"    ;;\n" +
			"esac\n"
		installFakeRelease(t, filepath.Join(extractDir, "bin"), script)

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
		script := "#!/bin/sh\n: > \"$0.$1\"\nread -r _ < \"$0.block\"\n"
		bin := installFakeRelease(t, filepath.Join(extractDir, "bin"), script)

		proc, err := StartExtractedRelease(t.Context(), extractDir, "fake_release", dir, CoreEnvConfig{}, server.URL, 5*time.Second)
		if err != nil {
			t.Fatalf("StartExtractedRelease: %v", err)
		}
		done := make(chan struct{})
		go func() {
			defer close(done)
			proc.Stop()
		}()
		const deadline = releaseStopCommandTimeout + releaseCmdWaitDelay + 2*time.Second
		select {
		case <-done:
		case <-time.After(deadline):
			// Terminate only this test's process. Its exit also cancels the stop command.
			_ = proc.cmd.Process.Kill()
			t.Fatalf("stalled stop exceeded %s", deadline)
		}
		if _, err := os.Stat(bin + ".stop"); err != nil {
			t.Fatalf("stop command did not enter the blocking fixture: %v", err)
		}
		select {
		case <-proc.exited:
		default:
			t.Fatal("Stop returned while process was still alive")
		}
	})
}

func TestFirstRetryEligibilityValidation(t *testing.T) {
	now := time.Now().UTC()
	for _, tc := range []struct {
		name      string
		info      *jetstream.ConsumerInfo
		storedSeq uint64
		wantErr   error
	}{
		{
			name: "delivered sequence does not match held message",
			info: &jetstream.ConsumerInfo{
				Config:    jetstream.ConsumerConfig{AckWait: 5 * time.Second},
				Delivered: jetstream.SequenceInfo{Stream: 8, Last: &now},
			},
			storedSeq: 7,
			wantErr:   errConsumerDeliveryMismatch,
		},
		{
			name: "missing delivery timestamp",
			info: &jetstream.ConsumerInfo{
				Config:    jetstream.ConsumerConfig{AckWait: 5 * time.Second},
				Delivered: jetstream.SequenceInfo{Stream: 7},
			},
			storedSeq: 7,
			wantErr:   errConsumerDeliveryTimeMissing,
		},
		{
			name: "non-positive ack wait",
			info: &jetstream.ConsumerInfo{
				Config:    jetstream.ConsumerConfig{AckWait: 0},
				Delivered: jetstream.SequenceInfo{Stream: 7, Last: &now},
			},
			storedSeq: 7,
			wantErr:   errConsumerAckWaitInvalid,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, _, err := firstRetryEligibility(tc.info, tc.storedSeq); !errors.Is(err, tc.wantErr) {
				t.Fatalf("firstRetryEligibility() err = %v, want %v", err, tc.wantErr)
			}
		})
	}

	t.Run("backoff overrides ack wait for first retry", func(t *testing.T) {
		info := &jetstream.ConsumerInfo{
			Config: jetstream.ConsumerConfig{
				AckWait: 30 * time.Second,
				BackOff: []time.Duration{5 * time.Second, 15 * time.Second},
			},
			Delivered: jetstream.SequenceInfo{Stream: 7, Last: &now},
		}
		deliveredAt, retryAt, err := firstRetryEligibility(info, 7)
		if err != nil {
			t.Fatalf("firstRetryEligibility: %v", err)
		}
		if !deliveredAt.Equal(now) || !retryAt.Equal(now.Add(5*time.Second)) {
			t.Fatalf("got delivered=%s retry=%s, want %s and %s", deliveredAt, retryAt, now, now.Add(5*time.Second))
		}
	})
}

func TestLedgerObservationAcrossRestart(t *testing.T) {
	const (
		ackWait   = 5 * time.Second
		storedSeq = uint64(42)
	)
	for _, tc := range []struct {
		name           string
		preKill        time.Duration
		restart        time.Duration
		availableAfter time.Duration
		wantCount      int
		wantMaxElapsed time.Duration
	}{
		{
			name:           "slow boot outlasts the original deadline",
			preKill:        2 * time.Second,
			restart:        30 * time.Second,
			availableAfter: 2 * time.Second,
			wantCount:      1,
			wantMaxElapsed: pollTimeout,
		},
		{
			name:           "fast boot waits for remaining first retry eligibility after pre-kill hold",
			preKill:        3 * time.Second,
			restart:        time.Second,
			availableAfter: pollTimeout + 500*time.Millisecond,
			wantCount:      1,
			wantMaxElapsed: pollTimeout + time.Second,
		},
		{
			name:           "pre-kill hold does not extend retry eligibility to kill time",
			preKill:        3 * time.Second,
			restart:        time.Second,
			availableAfter: pollTimeout + 2*time.Second,
			wantCount:      0,
			wantMaxElapsed: pollTimeout + time.Second,
		},
		{
			name:           "no row stays a bounded failure after a slow boot",
			preKill:        3 * time.Second,
			restart:        30 * time.Second,
			availableAfter: 2 * pollTimeout,
			wantCount:      0,
			wantMaxElapsed: pollTimeout,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				deliveredAt := time.Now().UTC()
				info := &jetstream.ConsumerInfo{
					Config:    jetstream.ConsumerConfig{AckWait: ackWait},
					Delivered: jetstream.SequenceInfo{Stream: storedSeq, Last: &deliveredAt},
				}
				_, retryAt, err := firstRetryEligibility(info, storedSeq)
				if err != nil {
					t.Fatalf("firstRetryEligibility: %v", err)
				}
				time.Sleep(tc.preKill)
				time.Sleep(tc.restart)
				ready := time.Now()
				var obs ledgerPoll
				pollLedgerRow(retryAt, &obs, func() int {
					elapsed := time.Since(ready)
					if obs.attempts == 1 && elapsed != 0 {
						t.Fatalf("first query delayed by %s after readiness", elapsed)
					}
					if elapsed >= tc.wantMaxElapsed {
						t.Fatalf("query began at %s, deadline %s", elapsed, tc.wantMaxElapsed)
					}
					if elapsed < tc.availableAfter {
						return 0
					}
					return 1
				})
				if obs.count != tc.wantCount || obs.attempts < 2 || obs.elapsed > tc.wantMaxElapsed {
					t.Fatalf("count=%d attempts=%d elapsed=%s, want count=%d attempts>=2 elapsed<=%s",
						obs.count, obs.attempts, obs.elapsed, tc.wantCount, tc.wantMaxElapsed)
				}
			})
		})
	}

	t.Run("fatal query records attempt and elapsed duration before exit", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			var obs ledgerPoll
			var deferred ledgerPoll
			done := make(chan struct{})
			go func() {
				defer close(done)
				defer func() { deferred = obs }()
				calls := 0
				pollLedgerRow(time.Time{}, &obs, func() int {
					calls++
					if calls == 3 {
						runtime.Goexit()
					}
					return 0
				})
			}()
			<-done
			if deferred.attempts != 3 || deferred.elapsed != 2*pollInterval || deferred.count != 0 {
				t.Fatalf("aborted poll recorded %+v, want count=0 attempts=3 elapsed=%s", deferred, 2*pollInterval)
			}
		})
	})
}
