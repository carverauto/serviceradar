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
	targets          targetItemsPayload
}

type syncWatermark struct {
	ExternalRevisionID string
	SecretsMasked      bool
}

func (w syncWatermark) satisfies(revID string, requestMaskSecrets bool) bool {
	if w.ExternalRevisionID == "" || w.ExternalRevisionID != revID {
		return false
	}
	return requestMaskSecrets || !w.SecretsMasked
}

type syncTarget struct {
	DeviceUID    string
	DeviceID     string
	VendorSyntax string
	Watermarks   map[sdk.NcmConfigKind]syncWatermark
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
		targets:          targets,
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
	inst, devID, ok := parseOpenTextIntegrationID(integrationID)
	if !ok || inst != instanceID {
		return syncTarget{}, runError("opentext_nom_config_device_id_invalid")
	}
	parsedID, valid := parseDeviceID(devID)
	if !valid {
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

func extractWatermarks(item map[string]any) map[sdk.NcmConfigKind]syncWatermark {
	rawMap, ok := lookupNestedField(item, "metadata.external_revision_ids").(map[string]any)
	if !ok {
		return nil
	}
	watermarks := make(map[sdk.NcmConfigKind]syncWatermark)
	for kindKey, value := range rawMap {
		kind, ok := parseSingleConfigKind(kindKey)
		if !ok {
			continue
		}
		entryMap, ok := value.(map[string]any)
		if !ok {
			continue
		}
		revID := strings.TrimSpace(checkItemString(entryMap["external_revision_id"]))
		secretsMasked, hasMasked := entryMap["secrets_masked"].(bool)
		if revID == "" || !hasMasked {
			continue
		}
		watermarks[kind] = syncWatermark{
			ExternalRevisionID: revID,
			SecretsMasked:      secretsMasked,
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

	delivered := run.targets.deliveredCount()
	batch := sdk.NewNcmConfigBatch()
	coverage := sdk.NcmConfigCoverage{
		TargetsDelivered: delivered,
	}
	if run.targets.Truncated && run.targets.Total > delivered {
		coverage.TargetsTruncated = run.targets.Total - delivered
	}

	processed := 0
	overBudget := false
	var earlyResult *sdk.Result

	pageErr := forEachTargetPage(run.targets, defaultTargetPageLimit, func(items []map[string]any) (bool, error) {
		for _, item := range items {
			if overBudget || processed >= run.maxTargets {
				coverage.TargetsSkipped += delivered - processed
				return true, nil
			}
			if budgetSpent() {
				overBudget = true
				coverage.TargetsSkipped += delivered - processed
				return true, nil
			}

			processed++
			remainingTargets := delivered - processed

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
					batch.MarkIncomplete()
					batch.WithCoverage(coverage)
					earlyResult = buildNcmBatchResult(batch, err, syncBatchSummary(coverage, true))
					return true, nil
				}
				coverage.TargetsFailed++
				continue
			}

			deviceSynced := false
			deviceUnchanged := false
			deviceFailed := false
			deviceInterrupted := false

			for _, kind := range run.options.ConfigKinds {
				rev, exists := revisions[kind]
				if !exists {
					continue
				}

				if watermark, hasWM := target.Watermarks[kind]; hasWM && watermark.satisfies(rev.ConfigID, run.options.MaskSecrets) {
					deviceUnchanged = true
					continue
				}

				if budgetSpent() {
					overBudget = true
					deviceInterrupted = true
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
						deviceInterrupted = true
						break
					}
					if isFatalAuthError(err) {
						coverage.TargetsFailed++
						coverage.TargetsSkipped += remainingTargets
						batch.MarkIncomplete()
						batch.WithCoverage(coverage)
						earlyResult = buildNcmBatchResult(batch, err, syncBatchSummary(coverage, true))
						return true, nil
					}
					deviceFailed = true
					continue
				}

				if budgetSpent() {
					stored.Body = ""
					overBudget = true
					deviceInterrupted = true
					break
				}

				entry, stageErr := stageStoredConfig(stored)
				stored.Body = ""
				if stageErr != nil {
					coverage.TargetsFailed++
					coverage.TargetsSkipped += remainingTargets
					batch.MarkIncomplete()
					batch.WithCoverage(coverage)
					earlyResult = buildNcmBatchResult(batch, stageErr, syncBatchSummary(coverage, true))
					return true, nil
				}
				batch.AddEntry(entry)
				deviceSynced = true
			}

			switch {
			case deviceFailed:
				coverage.TargetsFailed++
			case deviceInterrupted:
				coverage.TargetsSkipped++
			case deviceSynced:
				coverage.TargetsSynced++
			case deviceUnchanged:
				coverage.TargetsUnchanged++
			default:
				coverage.TargetsSkipped++
			}
		}

		if (overBudget || processed >= run.maxTargets) && processed < delivered {
			coverage.TargetsSkipped += delivered - processed
			return true, nil
		}
		return false, nil
	})

	if earlyResult != nil {
		return earlyResult, nil
	}
	if pageErr != nil {
		if processed < delivered {
			coverage.TargetsSkipped += delivered - processed
		}
		batch.MarkIncomplete()
		batch.WithCoverage(coverage)
		return buildNcmBatchResult(batch, pageErr, syncBatchSummary(coverage, true)), nil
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
