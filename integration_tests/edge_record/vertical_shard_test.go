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
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// Allow the fixture policy's five-minute generation lock budget plus
// time to create the clone. Describing it only reads connection metadata.
const (
	shardCloneTimeout    = 6 * time.Minute
	shardDescribeTimeout = 30 * time.Second
)

var (
	errShardUnset  = errors.New("SERVICERADAR_TEST_DB_SHARD is unset; BUILD.bazel's env names this target's disposable database shard")
	errShardStatus = errors.New("provision_generation_edge_record did not clone the shard")
)

// provisionAndDescribeShard creates this test's own disposable
// sr_core_test_<run>_<shard> database and returns its connection identity.
//
// The shard is SERVICERADAR_TEST_DB_SHARD, set by this target's BUILD `env`
// -- the same variable the Elixir lanes use to name their clones. Under the
// generation lifecycle buildbuddy.yaml runs, `sr_core_test_<run>` is only the
// generation lease id: the lanes' databases are `_<lane>` clones of the ready
// generation and no unsuffixed database exists, so this test clones a shard
// of its own the same way instead of assuming a shared run database.
func provisionAndDescribeShard(ctx context.Context) (*ShardCNPGConfig, error) {
	shard := os.Getenv("SERVICERADAR_TEST_DB_SHARD")
	if shard == "" {
		return nil, errShardUnset
	}
	if err := provisionShard(ctx, shard); err != nil {
		return nil, err
	}
	return describeShard(ctx)
}

// provisionShard executes //rust/integration-db:provision_generation_edge_record
// as a real subprocess to clone sr_core_test_<run>_<shard> from the READY
// schema generation the BazelCI lifecycle prepared (buildbuddy.yaml's
// prepare_generation step) -- the same clone_generation path
// provision_generation takes for the Elixir lanes, aimed at a shard no lane
// uses. The binary's Bazel `args`/`env` apply only under `bazel run`, so the
// operation and the shard list are passed explicitly here. teardown_db drops
// every sr_core_test_<run>_% database at the end of the run, so nothing new
// cleans up.
func provisionShard(ctx context.Context, shard string) error {
	binPath, err := resolveRlocation(provisionShardRlocation)
	if err != nil {
		return fmt.Errorf("resolve provision_generation_edge_record rlocation: %w", err)
	}

	env := append(os.Environ(), "SERVICERADAR_TEST_DB_SHARDS="+shard)
	stdout, err := runShardCommand(ctx, shardCloneTimeout, binPath, env, "clone")
	if err != nil {
		return fmt.Errorf("run provision_generation_edge_record clone: %w", err)
	}

	var out struct {
		Status string `json:"status"`
	}
	if err := json.Unmarshal(bytes.TrimSpace(stdout), &out); err != nil {
		return fmt.Errorf("parse provision_generation_edge_record output %q: %w", stdout, err)
	}
	if out.Status != "cloned" {
		return fmt.Errorf("%w: status %q, want cloned", errShardStatus, out.Status)
	}
	return nil
}

// describeShard executes //rust/integration-db:describe_shard as a real
// subprocess and parses its one line of stdout JSON into a ShardCNPGConfig
// (release_env.go). It reads SERVICERADAR_TEST_DB_SHARD from this process's
// environment and only resolves and reports the identity, per its own
// moduledoc; provisionShard must already have created the clone.
func describeShard(ctx context.Context) (*ShardCNPGConfig, error) {
	binPath, err := resolveRlocation(describeShardRlocation)
	if err != nil {
		return nil, fmt.Errorf("resolve describe_shard rlocation: %w", err)
	}

	stdout, err := runShardCommand(ctx, shardDescribeTimeout, binPath, nil)
	if err != nil {
		return nil, fmt.Errorf("run describe_shard: %w", err)
	}

	var cfg ShardCNPGConfig
	if err := json.Unmarshal(bytes.TrimSpace(stdout), &cfg); err != nil {
		return nil, fmt.Errorf("parse describe_shard output (%d bytes, withheld: it carries the fixture credentials): %w", len(stdout), err)
	}
	return &cfg, nil
}

func runShardCommand(ctx context.Context, timeout time.Duration, bin string, env []string, args ...string) ([]byte, error) {
	cmdCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(cmdCtx, bin, args...)
	cmd.WaitDelay = releaseCmdWaitDelay
	cmd.Env = env
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	stdout, err := cmd.Output()
	if err != nil {
		if cmdCtx.Err() != nil {
			return nil, fmt.Errorf("shard command interrupted: %w", cmdCtx.Err())
		}
		return nil, fmt.Errorf("%w\nstderr: %s", err, stderr.String())
	}
	return stdout, nil
}

// freePorts returns n distinct TCP ports for releases that bind them later: core
// alone takes about half a minute to start before the gateway binds its ports.
// The ports are below 32768, where Linux starts its default ephemeral range, so
// no outgoing connection or ":0" listener can take one in the meantime.
func freePorts(t *testing.T, n int) []int {
	t.Helper()
	const first, limit = 20000, 32768
	ports := make([]int, 0, n)
	start := os.Getpid() % (limit - first)
	for i := range limit - first {
		if len(ports) == n {
			return ports
		}
		port := first + (start+i)%(limit-first)
		l, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", fmt.Sprintf(":%d", port))
		if err != nil {
			continue
		}
		_ = l.Close()
		ports = append(ports, port)
	}
	t.Fatalf("found %d of %d free ports", len(ports), n)
	return nil
}

// resolveCNPG creates this test's own clone of the CI schema generation by
// EXECUTING //rust/integration-db's provision_generation_edge_record and
// describe_shard binaries as real subprocesses (their declared data
// dependencies travel with them into this test's runfiles -- see
// provisionShardRlocation's doc comment for why this must not be a
// JSON-file-plus-env-var handoff), returning the clone's identity and the
// path of its CA PEM written under dir ("" when the fixture reported none).
func resolveCNPG(t *testing.T, dir string) (*ShardCNPGConfig, string) {
	t.Helper()

	cfg, err := provisionAndDescribeShard(t.Context())
	if err != nil {
		t.Fatalf("provision/describe shard database: %v", err)
	}
	caPath, err := cfg.WriteCAPEMFile(filepath.Join(dir, "cnpg-ca"))
	if err != nil {
		t.Fatalf("write CNPG CA pem: %v", err)
	}
	return cfg, caPath
}
