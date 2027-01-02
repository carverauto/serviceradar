package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const (
	// The plugin reads configs NA already stored; it never sends a device show
	// command such as "show running-config", which opens a live device session.
	// list config returns the device's stored revisions (oldest first), and
	// show config returns one revision (with -mask when mask_secrets is true).
	listConfigCommand            = "list config"
	showConfigCommand            = "show config"
	configBlockType              = "configuration"
	maxStoredConfigBytes         = sdk.MaxNcmConfigBytes
	maxStoredConfigEnvelopeBytes = sdk.MaxNcmConfigBytes + 2*1024*1024
	maxRetrieveBatchBytes        = 64 * 1024 * 1024
	maxConfigListBytes           = 4 * 1024 * 1024
	configRetrieveActionID       = "opentext-nom.config.retrieve"
)

// StoredConfig is a retrieved configuration body plus provenance metadata. The
// plugin does not parse interface stanzas; Core downparses staged artifacts into
// network_config_revisions.
type StoredConfig struct {
	DeviceID      string
	DeviceUID     string
	ConfigKind    sdk.NcmConfigKind
	ConfigID      string
	RetrievedAt   string
	VendorSyntax  string
	SecretsMasked bool
	Body          string
	Hash          string
}

type configRetrieveOptions struct {
	ConfigKinds []sdk.NcmConfigKind
	MaskSecrets bool
}

func defaultConfigRetrieveOptions() configRetrieveOptions {
	return configRetrieveOptions{
		ConfigKinds: []sdk.NcmConfigKind{sdk.NcmConfigKindRunning},
		MaskSecrets: true,
	}
}

func parseConfigRetrieveOptions(raw map[string]json.RawMessage) (configRetrieveOptions, error) {
	opts := defaultConfigRetrieveOptions()
	if rawKinds := optionRawValue(raw, configKindsKey); len(strings.TrimSpace(string(rawKinds))) > 0 && string(rawKinds) != "null" {
		kinds, err := parseConfigKinds(rawKinds)
		if err != nil {
			return configRetrieveOptions{}, err
		}
		opts.ConfigKinds = kinds
	}
	if rawMask := optionRawValue(raw, maskSecretsKey); len(strings.TrimSpace(string(rawMask))) > 0 && string(rawMask) != "null" {
		var mask bool
		if err := json.Unmarshal(rawMask, &mask); err != nil {
			return configRetrieveOptions{}, runError("opentext_nom_mask_secrets_invalid")
		}
		opts.MaskSecrets = mask
	}
	return opts, nil
}

func optionRawValue(raw map[string]json.RawMessage, key string) json.RawMessage {
	if value := invocationInputValue(raw, key); len(strings.TrimSpace(string(value))) > 0 {
		return value
	}
	return raw[key]
}

func parseConfigKinds(encoded json.RawMessage) ([]sdk.NcmConfigKind, error) {
	var rawKinds []string
	if err := json.Unmarshal(encoded, &rawKinds); err != nil || len(rawKinds) == 0 || len(rawKinds) > 2 {
		return nil, runError("opentext_nom_config_kinds_invalid")
	}
	seen := make(map[sdk.NcmConfigKind]bool, len(rawKinds))
	kinds := make([]sdk.NcmConfigKind, 0, len(rawKinds))
	for _, raw := range rawKinds {
		kind, ok := parseSingleConfigKind(raw)
		if !ok || seen[kind] {
			return nil, runError("opentext_nom_config_kinds_invalid")
		}
		seen[kind] = true
		kinds = append(kinds, kind)
	}
	return kinds, nil
}

func parseSingleConfigKind(raw string) (sdk.NcmConfigKind, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case string(sdk.NcmConfigKindRunning):
		return sdk.NcmConfigKindRunning, true
	case string(sdk.NcmConfigKindStartup):
		return sdk.NcmConfigKindStartup, true
	default:
		return "", false
	}
}

func matchConfigKindBlockType(blockType string) (sdk.NcmConfigKind, bool) {
	switch strings.ToLower(strings.TrimSpace(blockType)) {
	case configBlockType:
		return sdk.NcmConfigKindRunning, true
	case "startup", "startup configuration", "startup-config", "startup_config":
		return sdk.NcmConfigKindStartup, true
	default:
		return "", false
	}
}

type storedConfigRevision struct {
	ConfigID    string
	BlockType   string
	CreateDate  string
	RetrievedAt string
	Kind        sdk.NcmConfigKind
}

func (c *Collector) RetrieveRunningConfig(
	ctx context.Context,
	cfg Config,
	deviceID string,
	deviceUID string,
) (StoredConfig, error) {
	configs, err := c.RetrieveDeviceConfigs(ctx, cfg, deviceID, deviceUID, defaultConfigRetrieveOptions(), "")
	if err != nil {
		return StoredConfig{}, err
	}
	return configs[0], nil
}

func (c *Collector) RetrieveDeviceConfigs(
	ctx context.Context,
	cfg Config,
	deviceID string,
	deviceUID string,
	opts configRetrieveOptions,
	vendorSyntax string,
) ([]StoredConfig, error) {
	configs, _, err := c.retrieveDeviceConfigsBounded(ctx, cfg, deviceID, deviceUID, opts, vendorSyntax, maxRetrieveBatchBytes)
	return configs, err
}

func (c *Collector) retrieveDeviceConfigsBounded(
	ctx context.Context,
	cfg Config,
	deviceID string,
	deviceUID string,
	opts configRetrieveOptions,
	vendorSyntax string,
	remainingBytes int,
) ([]StoredConfig, int, error) {
	if c == nil || c.HTTP == nil {
		return nil, remainingBytes, runError("opentext_nom_transport_unavailable")
	}
	if err := cfg.Validate(); err != nil {
		return nil, remainingBytes, runError("opentext_nom_config_invalid")
	}
	deviceID = strings.TrimSpace(deviceID)
	parsedID, valid := parseDeviceID(deviceID)
	if !valid {
		return nil, remainingBytes, runError("opentext_nom_config_device_id_invalid")
	}
	deviceID = strconv.FormatInt(parsedID, 10)
	deviceUID = strings.TrimSpace(deviceUID)
	if deviceUID == "" {
		return nil, remainingBytes, runError("opentext_nom_config_device_uid_invalid")
	}
	if len(opts.ConfigKinds) == 0 {
		opts.ConfigKinds = defaultConfigRetrieveOptions().ConfigKinds
	}

	revisions, err := c.listStoredRevisions(ctx, cfg, deviceID, opts.ConfigKinds, time.Time{})
	if err != nil {
		return nil, remainingBytes, err
	}

	configs := make([]StoredConfig, 0, len(revisions))
	for _, kind := range opts.ConfigKinds {
		rev, exists := revisions[kind]
		if !exists {
			continue
		}
		if remainingBytes <= 0 {
			clearStoredConfigBodies(configs)
			return nil, 0, runError("opentext_nom_config_too_large")
		}
		stored, err := c.fetchStoredConfig(ctx, cfg, deviceID, deviceUID, rev, vendorSyntax, opts.MaskSecrets, time.Time{})
		if err != nil {
			clearStoredConfigBodies(configs)
			return nil, remainingBytes, err
		}
		if len(stored.Body) > remainingBytes {
			stored.Body = ""
			clearStoredConfigBodies(configs)
			return nil, 0, runError("opentext_nom_config_too_large")
		}
		remainingBytes -= len(stored.Body)
		configs = append(configs, stored)
	}
	if len(configs) == 0 {
		return nil, remainingBytes, runError("opentext_nom_config_not_found")
	}
	return configs, remainingBytes, nil
}

func clearStoredConfigBodies(configs []StoredConfig) {
	for i := range configs {
		configs[i].Body = ""
	}
}

func (c *Collector) listStoredRevisions(
	ctx context.Context,
	cfg Config,
	deviceID string,
	kinds []sdk.NcmConfigKind,
	deadline time.Time,
) (map[sdk.NcmConfigKind]storedConfigRevision, error) {
	listed, err := c.postCommand(ctx, cfg, listConfigCommand, map[string]any{"deviceid": deviceID}, maxConfigListBytes, deadline)
	if err != nil {
		return nil, err
	}
	return newestStoredRevisions(listed, kinds)
}

func (c *Collector) fetchStoredConfig(
	ctx context.Context,
	cfg Config,
	deviceID string,
	deviceUID string,
	rev storedConfigRevision,
	vendorSyntax string,
	maskSecrets bool,
	deadline time.Time,
) (StoredConfig, error) {
	parameters := map[string]any{"id": rev.ConfigID}
	if maskSecrets {
		parameters["mask"] = ""
	}
	shown, err := c.postCommand(ctx, cfg, showConfigCommand, parameters, maxStoredConfigEnvelopeBytes, deadline)
	if err != nil {
		return StoredConfig{}, err
	}
	body, err := decodeRunningConfigBody(shown)
	if err != nil {
		return StoredConfig{}, err
	}
	if len(body) > maxStoredConfigBytes {
		return StoredConfig{}, runError("opentext_nom_config_too_large")
	}
	sum := sumSHA256([]byte(body))
	return StoredConfig{
		DeviceID:      deviceID,
		DeviceUID:     deviceUID,
		ConfigKind:    rev.Kind,
		ConfigID:      rev.ConfigID,
		RetrievedAt:   rev.RetrievedAt,
		VendorSyntax:  strings.TrimSpace(vendorSyntax),
		SecretsMasked: maskSecrets,
		Body:          body,
		Hash:          hex.EncodeToString(sum[:]),
	}, nil
}

func stageStoredConfig(cfg StoredConfig) (sdk.NcmConfigEntry, error) {
	entry, err := sdk.StageNcmConfig(sdk.StageNcmConfigRequest{
		DeviceUID:          cfg.DeviceUID,
		ConfigKind:         cfg.ConfigKind,
		ConfigFormat:       sdk.NcmConfigFormatCLIText,
		VendorSyntax:       cfg.VendorSyntax,
		RetrievedAt:        cfg.RetrievedAt,
		ExternalRevisionID: cfg.ConfigID,
		SecretsMasked:      cfg.SecretsMasked,
		ContentType:        "text/plain",
		Body:               []byte(cfg.Body),
	})
	if err != nil {
		return sdk.NcmConfigEntry{}, runError("opentext_nom_config_artifact_failed")
	}
	return entry, nil
}

// postCommand sends one wrapper command and returns the body of a 200.
func (c *Collector) postCommand(
	ctx context.Context,
	cfg Config,
	command string,
	parameters map[string]any,
	maxBytes int,
	deadline time.Time,
) ([]byte, error) {
	payload, err := json.Marshal(map[string]any{"command": command, "parameters": parameters})
	if err != nil {
		return nil, runError("opentext_nom_request_invalid")
	}
	response, err := c.doWithRetryUntil(ctx, cfg, HTTPRequest{
		Method: http.MethodPost,
		URL:    cfg.APIURL,
		Headers: map[string]string{
			"Accept":       "application/json",
			"Content-Type": "application/json",
		},
		Body:      payload,
		TimeoutMS: cfg.RequestTimeoutSeconds * 1000,
	}, deadline)
	if err != nil {
		return nil, err
	}
	switch response.Status {
	case http.StatusOK:
	case http.StatusUnauthorized:
		return nil, runError("opentext_nom_auth_failed")
	case http.StatusForbidden:
		return nil, runError("opentext_nom_forbidden")
	case http.StatusBadRequest:
		// NA rejects the command itself, e.g. an unknown device or a bad
		// parameter, as distinct from the wrapper being unavailable.
		return nil, runError("opentext_nom_command_rejected")
	default:
		return nil, runError("opentext_nom_api_unavailable")
	}
	if len(response.Body) > maxBytes {
		return nil, runError("opentext_nom_config_too_large")
	}
	return response.Body, nil
}

type storedConfigRow struct {
	DeviceDataID json.Number `json:"deviceDataID"`
	BlockType    string      `json:"blockType"`
	CreateDate   string      `json:"createDate"`
}

// newestStoredRevisions picks the latest revision for each requested config kind.
// NA lists revisions oldest first, so order is not trusted: the newest
// createDate wins, and the higher revision ID breaks a tie or an unparseable date.
func newestStoredRevisions(raw []byte, requested []sdk.NcmConfigKind) (map[sdk.NcmConfigKind]storedConfigRevision, error) {
	var rows []storedConfigRow
	if err := json.Unmarshal(raw, &rows); err != nil {
		var envelope struct {
			Result []storedConfigRow `json:"result"`
		}
		if err := json.Unmarshal(raw, &envelope); err != nil {
			return nil, runError("opentext_nom_config_list_invalid")
		}
		rows = envelope.Result
	}

	wanted := make(map[sdk.NcmConfigKind]bool, len(requested))
	for _, kind := range requested {
		wanted[kind] = true
	}

	type candidate struct {
		id  int64
		at  time.Time
		rev storedConfigRevision
	}
	best := make(map[sdk.NcmConfigKind]candidate, len(wanted))
	for _, row := range rows {
		kind, ok := matchConfigKindBlockType(row.BlockType)
		if !ok || !wanted[kind] {
			continue
		}
		id, err := row.DeviceDataID.Int64()
		if err != nil || id <= 0 {
			continue
		}
		created := parseNATime(row.CreateDate)
		current, exists := best[kind]
		if !exists || created.After(current.at) || (created.Equal(current.at) && id > current.id) {
			retrievedAt := ""
			if !created.IsZero() {
				retrievedAt = created.UTC().Format(time.RFC3339Nano)
			}
			best[kind] = candidate{
				id: id,
				at: created,
				rev: storedConfigRevision{
					ConfigID:    strconv.FormatInt(id, 10),
					BlockType:   strings.TrimSpace(row.BlockType),
					CreateDate:  strings.TrimSpace(row.CreateDate),
					RetrievedAt: retrievedAt,
					Kind:        kind,
				},
			}
		}
	}
	if len(best) == 0 {
		return nil, runError("opentext_nom_config_not_found")
	}
	revisions := make(map[sdk.NcmConfigKind]storedConfigRevision, len(best))
	for kind, entry := range best {
		revisions[kind] = entry.rev
	}
	return revisions, nil
}

func newestStoredConfigID(raw []byte) (string, error) {
	revisions, err := newestStoredRevisions(raw, []sdk.NcmConfigKind{sdk.NcmConfigKindRunning})
	if err != nil {
		return "", err
	}
	return revisions[sdk.NcmConfigKindRunning].ConfigID, nil
}

// parseNATime reads NA's "2026-09-21T18:52:05.864Z[UTC]" timestamps. An
// unparseable value is the zero time, which never beats a parsed one.
func parseNATime(value string) time.Time {
	value = strings.TrimSpace(value)
	if i := strings.IndexByte(value, '['); i >= 0 {
		value = value[:i]
	}
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return time.Time{}
	}
	return parsed
}

func decodeRunningConfigBody(raw []byte) (string, error) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return "", runError("opentext_nom_config_empty")
	}
	if strings.HasPrefix(trimmed, "{") {
		var envelope map[string]any
		if err := json.Unmarshal(raw, &envelope); err != nil {
			return "", runError("opentext_nom_config_invalid")
		}
		if text, ok := runningConfigText(envelope); ok {
			return text, nil
		}
		// The automation wrapper nests its payload the same way list device
		// responses do (see decodeDeviceRows).
		for _, key := range []string{"result", "data"} {
			switch value := envelope[key].(type) {
			case string:
				if strings.TrimSpace(value) != "" && utf8.ValidString(value) {
					return value, nil
				}
			case map[string]any:
				if text, ok := runningConfigText(value); ok {
					return text, nil
				}
			}
		}
		return "", runError("opentext_nom_config_invalid")
	}
	if strings.HasPrefix(trimmed, "\"") {
		var text string
		if err := json.Unmarshal([]byte(trimmed), &text); err != nil {
			return "", runError("opentext_nom_config_invalid")
		}
		if strings.TrimSpace(text) == "" || !utf8.ValidString(text) {
			return "", runError("opentext_nom_config_invalid")
		}
		return text, nil
	}
	if strings.HasPrefix(trimmed, "<") || json.Valid([]byte(trimmed)) {
		return "", runError("opentext_nom_config_invalid")
	}
	if !utf8.ValidString(trimmed) {
		return "", runError("opentext_nom_config_invalid")
	}
	return trimmed, nil
}

func runningConfigText(envelope map[string]any) (string, bool) {
	for _, key := range []string{"config", "output", "runningConfig", "running_config", "body"} {
		if text, ok := envelope[key].(string); ok && strings.TrimSpace(text) != "" && utf8.ValidString(text) {
			return text, true
		}
	}
	return "", false
}
