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

package cli

import (
	"encoding/json"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestGNMIEnrollRendering_LocalLeafAndHAPair(t *testing.T) {
	outDir := t.TempDir()
	cfg := &CmdConfig{}
	err := (EnrollHandler{}).Parse([]string{
		"--collector-type", "gnmi",
		"--target-nats", "local-leaf",
		"--edge-site", "site-east",
		"--ha-pair",
		"--config-dir", outDir,
		"--cert-dir", filepath.Join(outDir, "certs"),
		"--creds-dir", filepath.Join(outDir, "creds"),
	}, cfg)
	if err != nil {
		t.Fatalf("parse enroll flags: %v", err)
	}

	if err := RunEnroll(cfg); err != nil {
		t.Fatalf("RunEnroll: %v", err)
	}

	for _, replica := range []string{"pool-site-east-01", "pool-site-east-02"} {
		envPath := filepath.Join(outDir, replica, gnmiEnvFilename)
		cfgPath := filepath.Join(outDir, replica, gnmiConfigFilename)

		envData, err := os.ReadFile(envPath)
		if err != nil {
			t.Fatalf("read %s: %v", envPath, err)
		}
		envStr := string(envData)
		for _, wantLine := range []string{
			"SERVICERADAR_GNMI_POOL_ID=pool-site-east",
			"SERVICERADAR_GNMI_REPLICA_ID=" + replica,
			"SERVICERADAR_GNMI_TARGET_NATS=local-leaf",
			"SERVICERADAR_GNMI_EDGE_SITE=site-east",
			"SERVICERADAR_GNMI_NATS_URL=tls://127.0.0.1:4222",
			"SERVICERADAR_GNMI_NATS_DOMAIN=edge_siteeast",
			"SERVICERADAR_GNMI_DESIRED_BUCKET=serviceradar-gnmi-desired",
			"SERVICERADAR_GNMI_LEASE_BUCKET=gnmi_block_leases",
			"SERVICERADAR_GNMI_LEASE_BLOCKS=128",
			"SERVICERADAR_GNMI_HA_PAIR=true",
			"SERVICERADAR_GNMI_REPLICAS=2",
		} {
			if !strings.Contains(envStr, wantLine) {
				t.Errorf("%s missing %q\n%s", envPath, wantLine, envStr)
			}
		}

		cfgBytes, err := os.ReadFile(cfgPath)
		if err != nil {
			t.Fatalf("read %s: %v", cfgPath, err)
		}
		var repCfg GNMIReplicaConfig
		if err := json.Unmarshal(cfgBytes, &repCfg); err != nil {
			t.Fatalf("decode %s: %v", cfgPath, err)
		}
		if repCfg.PoolID != "pool-site-east" || repCfg.ReplicaID != replica {
			t.Errorf("unexpected pool/replica: %+v", repCfg)
		}
		if repCfg.NATSURL != "tls://127.0.0.1:4222" || repCfg.NATSDomain != "edge_siteeast" {
			t.Errorf("unexpected leaf NATS fields: %+v", repCfg)
		}
		if repCfg.DesiredBucket != defaultGNMIDesiredBucket || repCfg.LeaseBucket != defaultGNMILeaseBucket {
			t.Errorf("unexpected bucket fields: %+v", repCfg)
		}
		if !repCfg.HAPair || repCfg.Replicas != 2 {
			t.Errorf("expected HA pair flags on replica config: %+v", repCfg)
		}
	}

	// Re-running without --force must fail cleanly rather than overwriting.
	if err := RunEnroll(cfg); !errors.Is(err, errGNMIBundleFileExists) {
		t.Fatalf("expected errGNMIBundleFileExists, got %v", err)
	}

	// Re-running with --force succeeds.
	cfg.EnrollForce = true
	if err := RunEnroll(cfg); err != nil {
		t.Fatalf("RunEnroll with --force: %v", err)
	}
}

func TestGNMIEnrollRendering_HubMultiReplica(t *testing.T) {
	outDir := t.TempDir()
	cfg := &CmdConfig{}
	err := (CollectorHandler{}).Parse([]string{
		"render",
		"--collector-type", "gnmi-collector",
		"--target-nats", "hub",
		"--pool-id", "pool-hub-west",
		"--replica-id", "gnmi-west",
		"--replicas", "3",
		"--nats-url", "tls://nats.example.com:4222",
		"--config-dir", outDir,
	}, cfg)
	if err != nil {
		t.Fatalf("parse collector render flags: %v", err)
	}

	if err := RunCollectorCommand(cfg); err != nil {
		t.Fatalf("RunCollectorCommand: %v", err)
	}

	for _, replica := range []string{"gnmi-west-01", "gnmi-west-02", "gnmi-west-03"} {
		cfgPath := filepath.Join(outDir, replica, gnmiConfigFilename)
		data, err := os.ReadFile(cfgPath)
		if err != nil {
			t.Fatalf("read %s: %v", cfgPath, err)
		}
		var repCfg GNMIReplicaConfig
		if err := json.Unmarshal(data, &repCfg); err != nil {
			t.Fatalf("decode %s: %v", cfgPath, err)
		}
		if repCfg.TargetNATS != "hub" || repCfg.NATSDomain != "" {
			t.Errorf("hub replica must not set nats_domain: %+v", repCfg)
		}
		if repCfg.NATSURL != "tls://nats.example.com:4222" {
			t.Errorf("unexpected nats_url %q", repCfg.NATSURL)
		}
		if repCfg.Replicas != 3 || repCfg.HAPair {
			t.Errorf("expected replicas=3 ha_pair=false, got %+v", repCfg)
		}
	}
}

func TestGNMIEnrollValidationErrors(t *testing.T) {
	if err := RunEnroll(&CmdConfig{}); !errors.Is(err, errEnrollSource) {
		t.Fatalf("empty enroll without gnmi type err = %v, want %v", err, errEnrollSource)
	}

	cases := []struct {
		name    string
		args    []string
		wantErr error
	}{
		{
			name:    "local-leaf requires edge-site",
			args:    []string{"--collector-type", "gnmi", "--target-nats", "local-leaf"},
			wantErr: errGNMIEdgeSiteRequired,
		},
		{
			name:    "hub rejects edge-site",
			args:    []string{"--collector-type", "gnmi", "--target-nats", "hub", "--edge-site", "site-01"},
			wantErr: errGNMIEdgeSiteRequiresLeaf,
		},
		{
			name:    "invalid target-nats",
			args:    []string{"--collector-type", "gnmi", "--target-nats", "mesh"},
			wantErr: errGNMIInvalidTargetNATS,
		},
		{
			name:    "ha-pair conflicts with replicas=1",
			args:    []string{"--collector-type", "gnmi", "--ha-pair", "--replicas", "1"},
			wantErr: errGNMIHAPairReplicasConflict,
		},
		{
			name:    "zero replicas rejected",
			args:    []string{"--collector-type", "gnmi", "--replicas", "0"},
			wantErr: errGNMIReplicasInvalid,
		},
		{
			name:    "unsafe pool id rejected",
			args:    []string{"--collector-type", "gnmi", "--pool-id", "pool.bad"},
			wantErr: ErrPoolIDInvalidSubject,
		},
		{
			name:    "invalid output format rejected",
			args:    []string{"--collector-type", "gnmi", "--output", "yaml"},
			wantErr: errGNMIInvalidOutputFormat,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := &CmdConfig{}
			if err := (EnrollHandler{}).Parse(tc.args, cfg); err != nil {
				t.Fatalf("parse args: %v", err)
			}
			err := RunEnroll(cfg)
			if !errors.Is(err, tc.wantErr) {
				t.Fatalf("RunEnroll(%v) err = %v, want %v", tc.args, err, tc.wantErr)
			}
		})
	}
}

func TestGNMICollectorProvisionViaCoreAPI(t *testing.T) {
	var createCalls []map[string]interface{}

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-API-Key") != "synthetic-api-key" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/admin/edge-sites":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{
				"data": [{
					"id": "01945abc-1234-7000-8000-000000000001",
					"name": "East Lab",
					"slug": "site-east",
					"nats_leaf_url": "tls://leaf-east.example.com:4222",
					"leaf_server": {"client_url": "tls://127.0.0.1:4222"}
				}]
			}`))
		case r.Method == http.MethodPost && r.URL.Path == "/api/admin/collectors":
			var body map[string]interface{}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Fatalf("decode create body: %v", err)
			}
			createCalls = append(createCalls, body)
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write([]byte(`{"id":"pkg-gnmi-1","enrollment_token":"collectorpkg-v2:synthetic"}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	caFile := filepath.Join(t.TempDir(), "ca.pem")
	cert := srv.Certificate()
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert.Raw})
	if err := os.WriteFile(caFile, pemBytes, 0o600); err != nil {
		t.Fatalf("write caFile: %v", err)
	}

	outDir := t.TempDir()
	cfg := &CmdConfig{}
	err := (CollectorHandler{}).Parse([]string{
		"create",
		"--core-url", srv.URL,
		"--api-key", "synthetic-api-key",
		"--ca-file", caFile,
		"--collector-type", "gnmi",
		"--target-nats", "local-leaf",
		"--edge-site", "site-east",
		"--ha-pair",
		"--config-dir", outDir,
	}, cfg)
	if err != nil {
		t.Fatalf("parse collector create flags: %v", err)
	}

	if err := RunCollectorCommand(cfg); err != nil {
		t.Fatalf("RunCollectorCommand: %v", err)
	}

	if len(createCalls) != 2 {
		t.Fatalf("expected 2 collector create calls for HA pair, got %d", len(createCalls))
	}
	for _, call := range createCalls {
		if call["collector_type"] != "gnmi" {
			t.Errorf("collector_type = %v, want gnmi", call["collector_type"])
		}
		if call["edge_site_id"] != "01945abc-1234-7000-8000-000000000001" {
			t.Errorf("edge_site_id = %v", call["edge_site_id"])
		}
		overrides, ok := call["config_overrides"].(map[string]interface{})
		if !ok {
			t.Fatalf("missing config_overrides in %+v", call)
		}
		if overrides["desired_bucket"] != defaultGNMIDesiredBucket || overrides["lease_bucket"] != defaultGNMILeaseBucket {
			t.Errorf("unexpected bucket overrides: %+v", overrides)
		}
		if overrides["nats_domain"] != "edge_01945abc123470008000000000000001" {
			t.Errorf("nats_domain = %v", overrides["nats_domain"])
		}
	}

	// Verify rendered file reflects resolved leaf URL and JetStream domain.
	cfgBytes, err := os.ReadFile(filepath.Join(outDir, "pool-site-east-01", gnmiConfigFilename))
	if err != nil {
		t.Fatalf("read rendered config: %v", err)
	}
	var rep GNMIReplicaConfig
	if err := json.Unmarshal(cfgBytes, &rep); err != nil {
		t.Fatalf("decode rendered config: %v", err)
	}
	if rep.NATSURL != "tls://leaf-east.example.com:4222" {
		t.Errorf("NATSURL = %q, want resolved leaf URL", rep.NATSURL)
	}
	if rep.NATSDomain != "edge_01945abc123470008000000000000001" {
		t.Errorf("NATSDomain = %q", rep.NATSDomain)
	}
	if rep.PackageID != "pkg-gnmi-1" || rep.EnrollmentToken != "collectorpkg-v2:synthetic" {
		t.Errorf("missing provisioned package metadata: %+v", rep)
	}
}

func TestEdgePackageCreate_GNMICollector(t *testing.T) {
	cfg := &CmdConfig{}
	err := (EdgeHandler{}).Parse([]string{
		"package", "create",
		"--label", "edge-gnmi-pool",
		"--component-type", "gnmi-collector",
		"--target-nats", "local-leaf",
		"--edge-site", "site-west",
		"--ha-pair",
	}, cfg)
	if err != nil {
		t.Fatalf("EdgeHandler.Parse: %v", err)
	}

	componentType, err := normalizeComponentType(cfg.EdgePackageComponentType)
	if err != nil {
		t.Fatalf("normalizeComponentType: %v", err)
	}
	if componentType != componentTypeGNMICollector {
		t.Fatalf("componentType = %q, want %q", componentType, componentTypeGNMICollector)
	}

	payload, err := buildEdgePackageCreatePayload(cfg, componentType, "")
	if err != nil {
		t.Fatalf("buildEdgePackageCreatePayload: %v", err)
	}
	if payload["component_type"] != componentTypeGNMICollector {
		t.Fatalf("payload component_type = %v, want gnmi-collector", payload["component_type"])
	}
	if payload["site"] != "site-west" {
		t.Fatalf("payload site = %v, want site-west", payload["site"])
	}

	rawMeta, ok := payload["metadata_json"].(string)
	if !ok {
		t.Fatalf("expected metadata_json string, got %T", payload["metadata_json"])
	}
	var meta map[string]interface{}
	if err := json.Unmarshal([]byte(rawMeta), &meta); err != nil {
		t.Fatalf("decode metadata_json: %v", err)
	}
	if meta["pool_id"] != "pool-site-west" || meta["target_nats"] != "local-leaf" || meta["edge_site"] != "site-west" {
		t.Errorf("unexpected gnmi pool metadata: %+v", meta)
	}
	if meta["desired_bucket"] != defaultGNMIDesiredBucket || meta["lease_bucket"] != defaultGNMILeaseBucket {
		t.Errorf("unexpected gnmi bucket metadata: %+v", meta)
	}
	if meta["ha_pair"] != true || meta["replicas"] != float64(2) {
		t.Errorf("unexpected ha metadata: %+v", meta)
	}
}
