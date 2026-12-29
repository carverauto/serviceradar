package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func buildOrLocateSrctl(t *testing.T) string {
	t.Helper()

	if binary := os.Getenv("SRCTL_BINARY"); binary != "" {
		return filepath.Join(os.Getenv("TEST_SRCDIR"), os.Getenv("TEST_WORKSPACE"), binary)
	}

	binary := filepath.Join(t.TempDir(), "srctl")
	if output, err := exec.CommandContext(t.Context(), "go", "build", "-o", binary, ".").CombinedOutput(); err != nil {
		t.Fatalf("building srctl: %v: %s", err, output)
	}
	return binary
}

func TestSrctlCollectorRenderAndEnrollGNMI(t *testing.T) {
	binary := buildOrLocateSrctl(t)

	// 1. Render JSON pool bundle for local-leaf HA pair via `srctl collector render`.
	renderCmd := exec.CommandContext(
		t.Context(),
		binary,
		"collector", "render",
		"--collector-type", "gnmi",
		"--target-nats", "local-leaf",
		"--edge-site", "site-01",
		"--ha-pair",
		"--output", "json",
	)
	renderOut, err := renderCmd.CombinedOutput()
	if err != nil {
		t.Fatalf("srctl collector render failed: %v\n%s", err, renderOut)
	}

	var parsed struct {
		CollectorType string `json:"collector_type"`
		PoolID        string `json:"pool_id"`
		TargetNATS    string `json:"target_nats"`
		EdgeSite      string `json:"edge_site"`
		NATSURL       string `json:"nats_url"`
		NATSDomain    string `json:"nats_domain"`
		DesiredBucket string `json:"desired_bucket"`
		LeaseBucket   string `json:"lease_bucket"`
		HAPair        bool   `json:"ha_pair"`
		ReplicaCount  int    `json:"replicas"`
		Replicas      []struct {
			Config struct {
				ReplicaID string `json:"replica_id"`
			} `json:"config"`
			EnvContent string `json:"env_content"`
		} `json:"replica_bundles"`
	}
	if err := json.Unmarshal(renderOut, &parsed); err != nil {
		t.Fatalf("unmarshal render output: %v\n%s", err, renderOut)
	}
	if parsed.PoolID != "pool-site-01" || parsed.TargetNATS != "local-leaf" || parsed.NATSDomain != "edge_site01" {
		t.Fatalf("unexpected pool bundle: %+v", parsed)
	}
	if parsed.DesiredBucket != "serviceradar-gnmi-desired" || parsed.LeaseBucket != "gnmi_block_leases" {
		t.Fatalf("unexpected buckets: %+v", parsed)
	}
	if !parsed.HAPair || parsed.ReplicaCount != 2 || len(parsed.Replicas) != 2 {
		t.Fatalf("expected 2 HA replicas, got %+v", parsed)
	}

	// 2. Write hub replica bundles via `srctl enroll --collector-type gnmi-collector`.
	configDir := t.TempDir()
	enrollCmd := exec.CommandContext(
		t.Context(),
		binary,
		"enroll",
		"--collector-type", "gnmi-collector",
		"--target-nats", "hub",
		"--pool-id", "pool-hub-01",
		"--replicas", "2",
		"--config-dir", configDir,
	)
	if out, err := enrollCmd.CombinedOutput(); err != nil {
		t.Fatalf("srctl enroll gnmi-collector failed: %v\n%s", err, out)
	}
	for _, rep := range []string{"pool-hub-01-01", "pool-hub-01-02"} {
		if _, err := os.Stat(filepath.Join(configDir, rep, "gnmi-collector.env")); err != nil {
			t.Fatalf("missing env file for %s: %v", rep, err)
		}
		if _, err := os.Stat(filepath.Join(configDir, rep, "gnmi-collector.json")); err != nil {
			t.Fatalf("missing json config for %s: %v", rep, err)
		}
	}

	// 3. Invalid local-leaf invocation without --edge-site must fail non-zero.
	badCmd := exec.CommandContext(t.Context(), binary, "collector", "render", "--collector-type", "gnmi", "--target-nats", "local-leaf")
	if out, err := badCmd.CombinedOutput(); err == nil {
		t.Fatalf("expected failure for missing --edge-site, got success:\n%s", out)
	}
}
