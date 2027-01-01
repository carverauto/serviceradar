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

package mapper

import (
	"context"

	"time"

	"github.com/gosnmp/gosnmp"
)

// setupSNMPClient creates and configures an SNMP client without opening the socket.
func (e *DiscoveryEngine) setupSNMPClient(job *DiscoveryJob, target string) (*gosnmp.GoSNMP, error) {
	// Create SNMP client
	client, err := e.createSNMPClient(target, job.Params.Credentials)
	if err != nil {
		return nil, err
	}

	// Override timeout and retries if specified in job params
	if job.Params.Timeout > 0 {
		client.Timeout = job.Params.Timeout
	}

	if job.Params.Retries > 0 {
		client.Retries = job.Params.Retries
	}

	return client, nil
}

// connectSNMPClient attempts to connect to the SNMP client with a timeout
func (e *DiscoveryEngine) connectSNMPClient(
	ctx context.Context, client *gosnmp.GoSNMP, job *DiscoveryJob, snmpTargetIP string) error {
	connectCtx, connectCancel := context.WithTimeout(ctx, 10*time.Second)
	defer connectCancel()

	// The client uses DialContext and the request deadline for reads.
	// Never return a client whose connect goroutine is still running.
	client.Context = connectCtx
	err := client.Connect()
	client.Context = ctx
	if err != nil {
		e.logger.Error().Str("job_id", job.ID).Str("target_ip", snmpTargetIP).Err(err).Msg("SNMP connection failed")
		if connectCtx.Err() != nil {
			return ErrConnectionTimeout
		}
		return err
	}
	return nil
}

// performDiscoveryWithTimeout is a helper function to perform discovery operations with timeout
func (e *DiscoveryEngine) performDiscoveryWithTimeout(
	ctx context.Context,
	job *DiscoveryJob,
	client *gosnmp.GoSNMP,
	snmpTargetIP string,
	discoveryTypeName string,
	requiredType DiscoveryType,
	handlerFunc func(*DiscoveryJob, *gosnmp.GoSNMP, string),
) {
	if job.Params.Type == DiscoveryTypeFull || job.Params.Type == requiredType {
		phase, cancel := context.WithTimeout(ctx, 30*time.Second)
		defer cancel()
		client.Context = phase
		handlerFunc(job, client, snmpTargetIP)
		client.Context = ctx
		if err := phase.Err(); err != nil {
			e.logger.Warn().Err(err).Str("job_id", job.ID).Str("discovery_type", discoveryTypeName).
				Str("target_ip", snmpTargetIP).Msg("Discovery phase interrupted")
		}
	}
}

// performInterfaceDiscovery performs interface discovery with timeout
func (e *DiscoveryEngine) performInterfaceDiscovery(
	ctx context.Context, job *DiscoveryJob, client *gosnmp.GoSNMP, snmpTargetIP string) {
	e.performDiscoveryWithTimeout(
		ctx,
		job,
		client,
		snmpTargetIP,
		"Interface",
		DiscoveryTypeInterfaces,
		e.handleInterfaceDiscoverySNMP,
	)
}

// performTopologyDiscovery performs topology discovery with timeout
func (e *DiscoveryEngine) performTopologyDiscovery(
	ctx context.Context, job *DiscoveryJob, client *gosnmp.GoSNMP, snmpTargetIP string) {
	e.performDiscoveryWithTimeout(
		ctx,
		job,
		client,
		snmpTargetIP,
		"Topology",
		DiscoveryTypeTopology,
		e.handleTopologyDiscoverySNMP,
	)
}

func (e *DiscoveryEngine) scanTargetForSNMP(
	ctx context.Context, job *DiscoveryJob, snmpTargetIP string, mode snmpPollingMode,
) {
	hostname := e.lookupKnownDeviceName(job, snmpTargetIP)
	target := describeSNMPTarget(snmpTargetIP, hostname)

	// A target known from other evidence keeps its topology pass (see the
	// sysinfo-failure fallback below); every other pass skips it.
	if job.sysInfoSkippedThisRun(snmpTargetIP) &&
		(mode != snmpPollingModeTopology || e.lookupLocalDeviceID(job, snmpTargetIP) == "") {
		e.logger.Debug().
			Str("job_id", job.ID).
			Str("target_ip", snmpTargetIP).
			Str("polling_mode", string(mode)).
			Msgf("Skipping SNMP poll of %s: system info did not answer earlier in this run", target)

		return
	}

	e.logger.Debug().
		Str("job_id", job.ID).
		Str("target_ip", snmpTargetIP).
		Str("hostname", hostname).
		Msgf("SNMP scanning %s", target)

	// Setup SNMP client
	client, err := e.setupSNMPClient(job, snmpTargetIP)
	if err != nil {
		e.recordSNMPTargetFailure(job, snmpTargetIP, mode, err)
		e.logger.Error().
			Str("job_id", job.ID).
			Str("target_ip", snmpTargetIP).
			Str("hostname", hostname).
			Err(err).
			Msgf("Failed to setup SNMP client for %s", target)

		return
	}

	// Connect to SNMP client
	if err = e.connectSNMPClient(ctx, client, job, snmpTargetIP); err != nil {
		e.recordSNMPTargetFailure(job, snmpTargetIP, mode, err)
		return
	}

	// Closing the owned connection interrupts a blocked read on cancel.
	conn := client.Conn
	stopClose := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer func() {
		if stopClose() {
			_ = conn.Close()
		}
	}()

	// Query system information
	deviceSNMP, err := e.querySysInfoWithTimeout(client, job, snmpTargetIP, 15*time.Second)
	if ctx.Err() != nil {
		if job.ctx == nil || job.ctx.Err() == nil {
			e.recordSNMPTargetFailure(job, snmpTargetIP, mode, ctx.Err())
		}
		return
	}
	if err != nil {
		e.recordSNMPTargetFailure(job, snmpTargetIP, mode, err)
		e.reportSysInfoFailure(job, snmpTargetIP, hostname, err)

		// For topology mode, continue with LLDP/CDP/L2 polling when the target
		// is already known from other evidence (e.g., UniFi inventory).
		if mode == snmpPollingModeTopology {
			if localDeviceID := e.lookupLocalDeviceID(job, snmpTargetIP); localDeviceID != "" {
				e.logger.Info().
					Str("job_id", job.ID).
					Str("target_ip", snmpTargetIP).
					Str("local_device_id", localDeviceID).
					Msg("Continuing topology polling without sysinfo due to known device identity")
				e.performTopologyDiscovery(ctx, job, client, snmpTargetIP)
			}
		}

		return
	}

	e.recordSNMPTargetSysInfoSuccess(job, snmpTargetIP)
	e.reportSysInfoAnswered(job, snmpTargetIP, hostname)

	// Lock the job while modifying results and device map
	job.mu.Lock()
	e.addOrUpdateDeviceToResults(job, deviceSNMP)
	job.mu.Unlock()

	if mode == snmpPollingModeEnrichment {
		e.performInterfaceDiscovery(ctx, job, client, snmpTargetIP)
		e.performHardwareDiscovery(ctx, job, client, snmpTargetIP)
	}

	if mode == snmpPollingModeTopology {
		e.performTopologyDiscovery(ctx, job, client, snmpTargetIP)
	}
}
