package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const (
	configSyncActionID  = "opentext-nom.config.sync"
	configKindsKey      = "config_kinds"
	maskSecretsKey      = "mask_secrets"
	maxTargetsKey       = "max_targets"
	runBudgetSecondsKey = "run_budget_seconds"

	defaultMaxSyncTargets = 200
	maxSyncTargetsLimit   = 1000
	syncResultReserve     = 10 * time.Second
)

// ncmOnlyConfigKeys are plugin-config keys owned by config.retrieve and
// config.sync. They are stripped before the strict inventory config parse.
var ncmOnlyConfigKeys = []string{
	configKindsKey,
	maskSecretsKey,
	maxTargetsKey,
	runBudgetSecondsKey,
	"driver_name",
	"vendor",
	"model",
	"os",
}

type configSyncRun struct {
	options          configRetrieveOptions
	maxTargets       int
	runBudgetSeconds int
	items            []map[string]any
	total            int
	truncated        bool
}

type syncTarget struct {
	DeviceUID    string
	DeviceID     string
	VendorSyntax string
	Watermarks   map[sdk.NcmConfigKind]string
}

func parseConfigSyncRun(raw map[string]json.RawMessage) (configSyncRun, error) {
	opts, err := parseConfigRetrieveOptions(raw)
	if err != nil {
		return configSyncRun{}, err
	}
	maxTargets, err := parseBoundedIntOption(raw, maxTargetsKey, defaultMaxSyncTargets, 1, maxSyncTargetsLimit, "opentext_nom_sync_max_targets_invalid")
	if err != nil {
		return configSyncRun{}, err
	}
	runBudget, err := parseBoundedIntOption(raw, runBudgetSecondsKey, defaultRunBudgetSeconds, minRunBudgetSeconds, maxRunBudgetSeconds, "opentext_nom_sync_budget_invalid")
	if err != nil {
		return configSyncRun{}, err
	}
	targets, err := parseTargetItems(raw)
	if err != nil {
		return configSyncRun{}, err
	}
	return configSyncRun{
		options:          opts,
		maxTargets:       maxTargets,
		runBudgetSeconds: runBudget,
		items:            targets.Items,
		total:            targets.Total,
		truncated:        targets.Truncated,
	}, nil
}

func parseBoundedIntOption(raw map[string]json.RawMessage, key string, fallback, minVal, maxVal int, errCode string) (int, error) {
	value := optionRawValue(raw, key)
	trimmed := strings.TrimSpace(string(value))
	if trimmed == "" || trimmed == "null" {
		return fallback, nil
	}
	var parsed int
	if err := json.Unmarshal(value, &parsed); err != nil {
		return 0, runError(errCode)
	}
	if parsed < minVal || parsed > maxVal {
		return 0, runError(errCode)
	}
	return parsed, nil
}

// syncTargetFromItem extracts device identity, vendor metadata, and optional
// per-kind external revision watermarks from a delivered target item scoped to
// instanceID.
func syncTargetFromItem(item map[string]any, instanceID string) (syncTarget, error) {
	uid := firstItemString(item, "uid", "device_uid")
	if uid == "" {
		return syncTarget{}, runError("opentext_nom_config_device_uid_invalid")
	}

	instanceID = strings.TrimSpace(instanceID)
	if sourceInstance := firstItemString(item,
		"instance_id",
		"metadata.instance_id",
		"metadata.source_metadata.instance_id",
	); sourceInstance != "" && sourceInstance != instanceID {
		return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
	}

	integrationID := firstItemString(item,
		"integration_id",
		"metadata.integration_id",
		"metadata.source_metadata.integration_id",
	)
	var integrationDeviceID int64
	if strings.HasPrefix(integrationID, "opentext-nom:") {
		inst, devID, ok := parseOpenTextIntegrationID(integrationID)
		if !ok || inst != instanceID {
			return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
		}
		parsedInt, valid := parseDeviceID(devID)
		if !valid {
			return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
		}
		integrationDeviceID = parsedInt
	}

	rawID := firstItemString(item,
		"device_id",
		"na_device_id",
		"external_device_id",
		"source_object_id",
		"metadata.source_metadata.device_id",
		"metadata.na_device_id",
		"metadata.external_device_id",
	)
	var parsedID int64
	if rawID != "" {
		id, valid := parseDeviceID(rawID)
		if !valid {
			return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
		}
		if integrationDeviceID > 0 && id != integrationDeviceID {
			return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
		}
		parsedID = id
	} else if integrationDeviceID > 0 {
		parsedID = integrationDeviceID
	} else {
		return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
	}

	return syncTarget{
		DeviceUID:    uid,
		DeviceID:     strconv.FormatInt(parsedID, 10),
		VendorSyntax: mapVendorSyntax(deviceMetaFromItem(item)),
		Watermarks:   extractWatermarks(item),
	}, nil
}

// parseOpenTextIntegrationID parses "opentext-nom:v1:<instance>:device:<id>".
func parseOpenTextIntegrationID(integrationID string) (instanceID, deviceID string, ok bool) {
	rest, found := strings.CutPrefix(integrationID, "opentext-nom:v1:")
	if !found {
		return "", "", false
	}
	idx := strings.LastIndex(rest, ":device:")
	if idx <= 0 {
		return "", "", false
	}
	instanceID = strings.TrimSpace(rest[:idx])
	deviceID = strings.TrimSpace(rest[idx+len(":device:"):])
	if instanceID == "" || deviceID == "" {
		return "", "", false
	}
	return instanceID, deviceID, true
}

func extractWatermarks(item map[string]any) map[sdk.NcmConfigKind]string {
	watermarks := make(map[sdk.NcmConfigKind]string)

	for _, path := range []string{
		"external_revision_ids",
		"metadata.external_revision_ids",
	} {
		rawMap, ok := lookupNestedField(item, path).(map[string]any)
		if !ok {
			continue
		}
		for kindKey, value := range rawMap {
			kind, ok := parseSingleConfigKind(kindKey)
			if !ok {
				continue
			}
			revID := strings.TrimSpace(checkItemString(value))
			if revID != "" && watermarks[kind] == "" {
				watermarks[kind] = revID
			}
		}
	}

	if len(watermarks) == 0 {
		return nil
	}
	return watermarks
}

func (c *Collector) runConfigSync(
	ctx context.Context,
	cfg Config,
	run configSyncRun,
) (*sdk.Result, error) {
	if c == nil || c.HTTP == nil {
		return nil, runError("opentext_nom_transport_unavailable")
	}
	if err := cfg.Validate(); err != nil {
		return nil, runError("opentext_nom_config_invalid")
	}

	started := c.now()
	workBudget := time.Duration(run.runBudgetSeconds)*time.Second - syncResultReserve
	if workBudget < 0 {
		workBudget = 0
	}
	deadline := started.Add(workBudget)
	budgetSpent := func() bool {
		return !c.now().Before(deadline)
	}

	batch := sdk.NewNcmConfigBatch()
	coverage := sdk.NcmConfigCoverage{
		TargetsDelivered: len(run.items),
	}
	if run.truncated && run.total > len(run.items) {
		coverage.TargetsTruncated = run.total - len(run.items)
	}

	processed := 0
	overBudget := false
	for idx, item := range run.items {
		processed++
		remainingTargets := len(run.items) - idx - 1
		if overBudget || processed > run.maxTargets {
			coverage.TargetsSkipped++
			continue
		}
		if budgetSpent() {
			overBudget = true
			coverage.TargetsSkipped++
			continue
		}

		target, err := syncTargetFromItem(item, cfg.InstanceID)
		if err != nil {
			coverage.TargetsFailed++
			continue
		}

		revisions, err := c.listStoredRevisions(ctx, cfg, target.DeviceID, run.options.ConfigKinds, deadline)
		if err != nil {
			if errors.Is(err, errRunBudgetExhausted) {
				overBudget = true
				coverage.TargetsSkipped++
				continue
			}
			if isFatalAuthError(err) {
				coverage.TargetsFailed++
				coverage.TargetsSkipped += remainingTargets
				if len(batch.Entries) > 0 {
					batch.MarkIncomplete()
					batch.WithCoverage(coverage)
					return buildNcmBatchResult(batch, err, syncBatchSummary(coverage, true)), nil
				}
				return nil, err
			}
			coverage.TargetsFailed++
			continue
		}

		deviceSynced := false
		deviceUnchanged := false
		deviceFailed := false

		for _, kind := range run.options.ConfigKinds {
			rev, exists := revisions[kind]
			if !exists {
				continue
			}

			if watermark := target.Watermarks[kind]; watermark != "" && watermark == rev.ConfigID {
				deviceUnchanged = true
				continue
			}

			if budgetSpent() {
				overBudget = true
				break
			}

			stored, err := c.fetchStoredConfig(
				ctx,
				cfg,
				target.DeviceID,
				target.DeviceUID,
				rev,
				target.VendorSyntax,
				run.options.MaskSecrets,
				deadline,
			)
			if err != nil {
				if errors.Is(err, errRunBudgetExhausted) {
					overBudget = true
					break
				}
				if isFatalAuthError(err) {
					coverage.TargetsFailed++
					coverage.TargetsSkipped += remainingTargets
					if len(batch.Entries) > 0 {
						batch.MarkIncomplete()
						batch.WithCoverage(coverage)
						return buildNcmBatchResult(batch, err, syncBatchSummary(coverage, true)), nil
					}
					return nil, err
				}
				deviceFailed = true
				continue
			}

			if budgetSpent() {
				stored.Body = ""
				overBudget = true
				break
			}

			entry, stageErr := stageStoredConfig(stored)
			stored.Body = ""
			if stageErr != nil {
				coverage.TargetsFailed++
				coverage.TargetsSkipped += remainingTargets
				batch.MarkIncomplete()
				batch.WithCoverage(coverage)
				return buildNcmBatchResult(batch, stageErr, syncBatchSummary(coverage, true)), nil
			}
			batch.AddEntry(entry)
			deviceSynced = true
		}

		switch {
		case deviceFailed:
			coverage.TargetsFailed++
		case deviceSynced:
			coverage.TargetsSynced++
		case deviceUnchanged:
			coverage.TargetsUnchanged++
		default:
			coverage.TargetsSkipped++
		}
	}

	batch.WithCoverage(coverage)
	return buildNcmBatchResult(batch, nil, syncBatchSummary(coverage, false)), nil
}

func isFatalAuthError(err error) bool {
	code := safeErrorCode(err)
	return code == "opentext_nom_auth_failed" || code == "opentext_nom_forbidden"
}

func syncBatchSummary(coverage sdk.NcmConfigCoverage, incomplete bool) string {
	prefix := "OpenText NOM NCM config sync"
	if incomplete {
		prefix = "OpenText NOM NCM config sync incomplete"
	}
	return fmt.Sprintf(
		"%s: %d synced, %d unchanged, %d failed, %d skipped (delivered %d, truncated %d)",
		prefix,
		coverage.TargetsSynced,
		coverage.TargetsUnchanged,
		coverage.TargetsFailed,
		coverage.TargetsSkipped,
		coverage.TargetsDelivered,
		coverage.TargetsTruncated,
	)
}
