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
	"time"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

const (
	// The scan's cadence decides when packages are read again. This is how often
	// the agent looks whether that time has come, like the timer of the Linux
	// scanner.
	endpointInventoryScanCheckInterval = time.Hour
	// The configuration arrives from the gateway some time after the start.
	endpointInventoryScanConfigInterval = 2 * time.Minute
)

// endpointInventoryScanLoop scans the packages of a Mac or a Windows host, where
// the agent itself is the scanner. It writes to the spool that the status push
// uploads from.
func (p *PushLoop) endpointInventoryScanLoop(ctx context.Context) {
	timer := time.NewTimer(endpointInventoryScanConfigInterval)
	defer timer.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		}

		next := endpointInventoryScanCheckInterval
		scanned, err := p.runEndpointInventoryScan(ctx)
		if err != nil {
			p.logger.Warn().Err(err).Msg("Endpoint inventory scan failed")
		} else if !scanned {
			next = endpointInventoryScanConfigInterval
		}
		timer.Reset(next)
	}
}

// runEndpointInventoryScan returns false when the inventory is not enabled (yet)
// or another scan is running.
func (p *PushLoop) runEndpointInventoryScan(ctx context.Context) (bool, error) {
	if !p.tryAcquireEndpointInventoryFreshScanSlot() {
		return false, nil
	}
	defer p.releaseEndpointInventoryFreshScanSlot()

	cfg, err := p.endpointInventoryCommandConfig()
	if err != nil {
		return false, err
	}
	if !cfg.Enabled {
		return false, nil
	}

	scan, err := endpointinventory.NewRunner(cfg).Run(ctx)
	if err != nil {
		return false, err
	}

	return true, endpointinventory.WriteSpool(cfg, scan)
}
