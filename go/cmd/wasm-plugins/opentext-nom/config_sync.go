package main

import (
	"context"
	"encoding/json"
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
)

// ncmOnlyConfigKeys are plugin-config keys owned by config.retrieve and
// config.sync. They are stripped before the strict inventory config parse.
var ncmOnlyConfigKeys = []string{
	configKindsKey,
	maskSecretsKey,
	maxTargetsKey,
	runBudgetSecondsKey,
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
// per-kind external revision watermarks from a delivered target item.
func syncTargetFromItem(item map[string]any, requestedKinds []sdk.NcmConfigKind) (syncTarget, error) {
	uid := firstItemString(item, "uid", "device_uid")
	if uid == "" {
		return syncTarget{}, runError("opentext_nom_config_device_uid_invalid")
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
	if rawID == "" {
		rawID = extractDeviceIDFromIntegrationID(firstItemString(item,
			"integration_id",
			"metadata.integration_id",
			"metadata.source_metadata.integration_id",
		))
	}
	parsedID, valid := parseDeviceID(rawID)
	if !valid {
		return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
	}

	return syncTarget{
		DeviceUID:    uid,
		DeviceID:     strconv.FormatInt(parsedID, 10),
		VendorSyntax: mapVendorSyntax(deviceMetaFromItem(item)),
		Watermarks:   extractWatermarks(item, requestedKinds),
	}, nil
}

// extractDeviceIDFromIntegrationID extracts the trailing numeric NA device ID
// from "opentext-nom:v1:<instance>:device:<id>".
func extractDeviceIDFromIntegrationID(integrationID string) string {
	if !strings.HasPrefix(integrationID, "opentext-nom:v1:") {
		return ""
	}
	idx := strings.LastIndex(integrationID, ":device:")
	if idx < 0 {
		return ""
	}
	return strings.TrimSpace(integrationID[idx+len(":device:"):])
}

func extractWatermarks(item map[string]any, requestedKinds []sdk.NcmConfigKind) map[sdk.NcmConfigKind]string {
	watermarks := make(map[sdk.NcmConfigKind]string)

	for _, path := range []string{
		"external_revision_ids",
		"ncm_watermarks",
		"metadata.external_revision_ids",
		"metadata.ncm_watermarks",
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

	single := firstItemString(item,
		"external_revision_id",
		"metadata.external_revision_id",
		"metadata.ncm_external_revision_id",
	)
	if single != "" {
		if len(requestedKinds) == 1 {
			if watermarks[requestedKinds[0]] == "" {
				watermarks[requestedKinds[0]] = single
			}
		} else if watermarks[sdk.NcmConfigKindRunning] == "" {
			watermarks[sdk.NcmConfigKindRunning] = single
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
	budget := time.Duration(run.runBudgetSeconds) * time.Second
	batch := sdk.NewNcmConfigBatch()
	coverage := sdk.NcmConfigCoverage{
		TargetsDelivered: len(run.items),
	}
	if run.truncated && run.total > len(run.items) {
		coverage.TargetsTruncated = run.total - len(run.items)
	}

	processed := 0
	overBudget := false
	for _, item := range run.items {
		processed++
		if overBudget || processed > run.maxTargets {
			coverage.TargetsSkipped++
			continue
		}
		if c.now().Sub(started) > budget {
			overBudget = true
			coverage.TargetsSkipped++
			continue
		}

		target, err := syncTargetFromItem(item, run.options.ConfigKinds)
		if err != nil {
			coverage.TargetsFailed++
			continue
		}

		revisions, err := c.listStoredRevisions(ctx, cfg, target.DeviceID, run.options.ConfigKinds)
		if err != nil {
			if isFatalAuthError(err) {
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
		deviceFoundAny := false

		for _, kind := range run.options.ConfigKinds {
			rev, exists := revisions[kind]
			if !exists {
				continue
			}
			deviceFoundAny = true

			if watermark := target.Watermarks[kind]; watermark != "" && watermark == rev.ConfigID {
				deviceUnchanged = true
				continue
			}

			stored, err := c.fetchStoredConfig(
				ctx,
				cfg,
				target.DeviceID,
				target.DeviceUID,
				rev,
				target.VendorSyntax,
				run.options.MaskSecrets,
			)
			if err != nil {
				if isFatalAuthError(err) {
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

			entry, stageErr := stageStoredConfig(stored)
			stored.Body = ""
			if stageErr != nil {
				coverage.TargetsFailed++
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
		case !deviceFoundAny:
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
