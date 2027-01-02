package main

import (
	"context"
	"fmt"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func runPlugin() error {
	cfg, err := loadRuntimeConfig()
	if err != nil {
		return submitPluginError(err)
	}

	actionID := loadRuntimeActionID()
	if actionID == interfaceCheckActionID {
		run, err := parseConfigCheckRun(loadRawConfigMap())
		if err != nil {
			return submitPluginError(err)
		}
		return runConfigCheck(cfg, run)
	}

	if actionID == configSyncActionID {
		return runConfigSyncAction(cfg)
	}

	if actionID == configRetrieveActionID {
		return runConfigRetrieve(cfg)
	}

	snapshot, err := NewCollector(SDKHTTPDoer{}).Collect(context.Background(), cfg)
	if err != nil {
		return submitPluginError(err)
	}

	result, err := buildPluginResult(snapshot, cfg.MaxResultBytes)
	if err != nil {
		return submitPluginError(err)
	}
	return sdk.Execute(func() (*sdk.Result, error) { return result, nil })
}

func runConfigRetrieve(cfg Config) error {
	raw := loadRawConfigMap()
	devices, err := runtimeRetrieveDevices(raw)
	if err != nil {
		return submitPluginError(err)
	}
	opts, err := parseConfigRetrieveOptions(raw)
	if err != nil {
		return submitPluginError(err)
	}
	collector := NewCollector(SDKHTTPDoer{})
	retrievedByDevice := make([][]StoredConfig, 0, len(devices))
	remainingBytes := maxRetrieveBatchBytes
	for _, device := range devices {
		retrieved, nextRemaining, err := collector.retrieveDeviceConfigsBounded(
			context.Background(),
			cfg,
			device.DeviceID,
			device.DeviceUID,
			opts,
			device.VendorSyntax(),
			remainingBytes,
		)
		if err != nil {
			for i := range retrievedByDevice {
				clearStoredConfigBodies(retrievedByDevice[i])
			}
			if isFatalAuthError(err) {
				batch := sdk.NewNcmConfigBatch()
				batch.MarkIncomplete()
				coverage := sdk.NcmConfigCoverage{
					TargetsDelivered: len(devices),
					TargetsFailed:    1,
					TargetsSkipped:   len(devices) - 1,
				}
				batch.WithCoverage(coverage)
				summary := fmt.Sprintf(
					"OpenText NOM config retrieve aborted: %d failed, %d skipped (delivered %d)",
					coverage.TargetsFailed,
					coverage.TargetsSkipped,
					coverage.TargetsDelivered,
				)
				result := buildNcmBatchResult(batch, err, summary)
				return sdk.Execute(func() (*sdk.Result, error) { return result, nil })
			}
			return submitPluginError(err)
		}
		remainingBytes = nextRemaining
		retrievedByDevice = append(retrievedByDevice, retrieved)
	}

	batch := sdk.NewNcmConfigBatch()
	coverage := sdk.NcmConfigCoverage{TargetsDelivered: len(devices)}
	var stageError error
stageLoop:
	for deviceIdx := range retrievedByDevice {
		for configIdx := range retrievedByDevice[deviceIdx] {
			entry, err := stageStoredConfig(retrievedByDevice[deviceIdx][configIdx])
			retrievedByDevice[deviceIdx][configIdx].Body = ""
			if err != nil || entry.Artifact.ObjectKey == "" {
				stageError = runError("opentext_nom_config_artifact_failed")
				batch.MarkIncomplete()
				coverage.TargetsFailed++
				coverage.TargetsSkipped += len(retrievedByDevice) - deviceIdx - 1
				for rest := deviceIdx; rest < len(retrievedByDevice); rest++ {
					clearStoredConfigBodies(retrievedByDevice[rest])
				}
				break stageLoop
			}
			batch.AddEntry(entry)
		}
		coverage.TargetsSynced++
	}
	batch.WithCoverage(coverage)

	summary := fmt.Sprintf("OpenText NOM configs retrieved: %d entries across %d devices", len(batch.Entries), coverage.TargetsSynced)
	result := buildNcmBatchResult(batch, stageError, summary)
	return sdk.Execute(func() (*sdk.Result, error) { return result, nil })
}

func runConfigSyncAction(cfg Config) error {
	run, err := parseConfigSyncRun(loadRawConfigMap())
	if err != nil {
		return submitPluginError(err)
	}
	result, err := NewCollector(SDKHTTPDoer{}).runConfigSync(context.Background(), cfg, run)
	if err != nil {
		return submitPluginError(err)
	}
	return sdk.Execute(func() (*sdk.Result, error) { return result, nil })
}

func submitPluginError(err error) error {
	code := safeErrorCode(err)
	return sdk.Execute(func() (*sdk.Result, error) {
		return sdk.Critical(code), nil
	})
}
