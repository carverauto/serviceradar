/*
 * Copyright 2025 Carver Automation Corporation.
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

package agent

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"testing"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

func TestEndpointInventoryScanWritesTheSpoolOnceTheInventoryIsEnabled(t *testing.T) {
	dir := t.TempDir()
	status := &EndpointInventoryStatusConfig{
		ConfigPath:  filepath.Join(dir, "no-config.json"),
		SpoolPath:   endpointinventory.LatestPath(filepath.Join(dir, "spool")),
		CacheDir:    filepath.Join(dir, "cache"),
		ProfilePath: filepath.Join(dir, "profile", "runtime.json"),
		TmpDir:      filepath.Join(dir, "tmp"),
	}
	pl := newTestPushLoop(t, &Server{config: &ServerConfig{AgentID: "agent-1", EndpointInventory: status}}, nil, 0, nil)

	// Without a configuration from the gateway nothing is scanned.
	if scanned, err := pl.runEndpointInventoryScan(context.Background()); scanned || err != nil {
		t.Fatalf("scan before the configuration: scanned = %t, err = %v", scanned, err)
	}
	if _, err := os.Stat(status.SpoolPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("spool before the configuration: %v", err)
	}

	// The gateway names Linux package databases for every agent.
	enabled := true
	profile := endpointinventory.RuntimeProfile{Enabled: &enabled, Sources: []string{"dpkg"}}
	if _, err := endpointinventory.WriteRuntimeProfile(status.ProfilePath, status.TmpDir, profile); err != nil {
		t.Fatal(err)
	}
	if scanned, err := pl.runEndpointInventoryScan(context.Background()); !scanned || err != nil {
		t.Fatalf("scan: scanned = %t, err = %v", scanned, err)
	}

	data, err := os.ReadFile(status.SpoolPath)
	if err != nil {
		t.Fatal(err)
	}
	var payload endpointinventory.ScanPayload
	if err := json.Unmarshal(data, &payload); err != nil {
		t.Fatal(err)
	}
	want := []string{"dpkg"}
	switch runtime.GOOS {
	case "darwin":
		want = []string{"macos", "homebrew", "applications"}
	case "windows":
		want = []string{"windows"}
	}
	if !slices.Equal(payload.EnabledPlugins, want) {
		t.Fatalf("sources = %q, want %q", payload.EnabledPlugins, want)
	}
}
