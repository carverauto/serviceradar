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

package agent

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	agentgateway "github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/logger"
)

var errTestHostUpdaterUnavailable = errors.New("the privileged updater is not available to tests")

// TestMain can serve the reference add-on when a test launches this binary as a child.
func TestMain(m *testing.M) {
	if serveRelayReferenceAddon() {
		return
	}
	os.Exit(m.Run())
}

func newTestPushLoop(t *testing.T, server *Server, gateway *agentgateway.GatewayClient, interval time.Duration, log logger.Logger) *PushLoop {
	t.Helper()
	scratch := t.TempDir()
	return newPushLoop(server, gateway, interval, log, systemdAddonHost{
		runtimeRoot: filepath.Join(scratch, "runtime"),
		unitDir:     filepath.Join(scratch, "units"),
		install:     func(context.Context, AddonSystemdInstallRequest) error { return errTestHostUpdaterUnavailable },
		uninstall:   func(context.Context, []string) error { return errTestHostUpdaterUnavailable },
		activeState: func(string) (string, error) { return "", errTestHostUpdaterUnavailable },
	})
}
