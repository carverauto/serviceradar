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
	configs := make([]StoredConfig, 0, len(devices)*len(opts.ConfigKinds))
	for _, device := range devices {
		retrieved, err := collector.RetrieveDeviceConfigs(
			context.Background(),
			cfg,
			device.DeviceID,
			device.DeviceUID,
			opts,
			device.VendorSyntax(),
		)
		if err != nil {
			// Retrieve the whole bounded batch before opening any artifact stream.
			return submitPluginError(err)
		}
		configs = append(configs, retrieved...)
	}

	batch := sdk.NewNcmConfigBatch()
	coverage := sdk.NcmConfigCoverage{TargetsDelivered: len(devices)}
	syncedDevices := make(map[string]bool, len(devices))
	var stageError error
	for i := range configs {
		entry, err := stageStoredConfig(configs[i])
		deviceUID := configs[i].DeviceUID
		configs[i].Body = ""
		if err != nil || entry.Artifact.ObjectKey == "" {
			stageError = runError("opentext_nom_config_artifact_failed")
			batch.MarkIncomplete()
			coverage.TargetsFailed++
			break
		}
		batch.AddEntry(entry)
		syncedDevices[deviceUID] = true
	}
	coverage.TargetsSynced = len(syncedDevices)
	batch.WithCoverage(coverage)

	summary := fmt.Sprintf("OpenText NOM configs retrieved: %d entries across %d devices", len(batch.Entries), len(syncedDevices))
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
