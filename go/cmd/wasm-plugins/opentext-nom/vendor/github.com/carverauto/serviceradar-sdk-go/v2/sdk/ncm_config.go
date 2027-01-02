package sdk

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	// CapabilityNcmConfigIngestV1 declares that a plugin emits NCM config batches.
	CapabilityNcmConfigIngestV1 = "ncm-config-ingest:v1"

	// NcmConfigBatchSchemaV1 is the wire schema emitted in Result.Details and Labels["schema"].
	NcmConfigBatchSchemaV1 = "serviceradar.ncm_config_batch.v1"

	// NcmConfigResultKind is the Result.Labels["kind"] marker for NCM config batches.
	NcmConfigResultKind = "ncm_config_batch"

	// NcmConfigChunkBytes is the maximum payload size per artifact_write call (1 MiB).
	NcmConfigChunkBytes = 1024 * 1024

	// MaxNcmConfigBytes is the maximum supported config body size (16 MiB).
	MaxNcmConfigBytes = 16 * 1024 * 1024

	ncmObjectKeyPrefix = "ncm-config"
	ncmContentTypeJSON = "application/json"
	ncmContentTypeXML  = "application/xml"
	ncmContentTypeText = "text/plain"
)

// NcmConfigKind identifies the type of device configuration captured.
type NcmConfigKind string

const (
	NcmConfigKindRunning    NcmConfigKind = "running"
	NcmConfigKindStartup    NcmConfigKind = "startup"
	NcmConfigKindScopedGNMI NcmConfigKind = "scoped_gnmi"
)

// NcmConfigFormat identifies the serialization format of a captured config body.
type NcmConfigFormat string

const (
	NcmConfigFormatCLIText      NcmConfigFormat = "cli_text"
	NcmConfigFormatYangJSONIETF NcmConfigFormat = "yang_json_ietf"
	NcmConfigFormatYangJSON     NcmConfigFormat = "yang_json"
	NcmConfigFormatYangXML      NcmConfigFormat = "yang_xml"
)

var (
	errNcmInvalidConfigKind   = errors.New("ncm config kind must be running, startup, or scoped_gnmi")
	errNcmInvalidConfigFormat = errors.New("ncm config format must be cli_text, yang_json_ietf, yang_json, or yang_xml")
	errNcmMissingTarget       = errors.New("ncm config requires device_uid or a usable device_lookup selector")
	errNcmBodyEmpty           = errors.New("ncm config body must not be empty")
	errNcmBodyTooLarge        = errors.New("ncm config body exceeds maximum size")
	errNcmBodyInvalidUTF8     = errors.New("ncm config body must be valid UTF-8")
	errNcmInvalidRetrievedAt  = errors.New("ncm config retrieved_at must be valid RFC3339")
	errNcmShortWrite          = errors.New("ncm config artifact short write")
	errNcmDigestMismatch      = errors.New("ncm config artifact digest mismatch")
	errNcmResultNil           = errors.New("result is nil")
	errNcmBatchNil            = errors.New("ncm config batch is nil")
	errNcmBatchInvalidSchema  = errors.New("ncm config batch has invalid schema")
)

// NcmConfigBatch is the serviceradar.ncm_config_batch.v1 payload carried in Result.Details.
// Raw configuration bodies are never stored on this type; entries reference staged artifacts.
type NcmConfigBatch struct {
	Schema   string             `json:"schema"`
	Complete bool               `json:"complete"`
	Entries  []NcmConfigEntry   `json:"entries"`
	Coverage *NcmConfigCoverage `json:"coverage,omitempty"`
}

// MarshalJSON ensures Entries always serializes as [] rather than null.
func (b NcmConfigBatch) MarshalJSON() ([]byte, error) {
	type ncmConfigBatchJSON NcmConfigBatch
	wire := ncmConfigBatchJSON(b)
	if wire.Entries == nil {
		wire.Entries = []NcmConfigEntry{}
	}
	return json.Marshal(wire)
}

// NcmConfigEntry describes one staged device configuration snapshot.
type NcmConfigEntry struct {
	DeviceUID                string            `json:"device_uid,omitempty"`
	DeviceLookup             *NcmDeviceLookup  `json:"device_lookup,omitempty"`
	ConfigKind               NcmConfigKind     `json:"config_kind"`
	ConfigFormat             NcmConfigFormat   `json:"config_format"`
	VendorSyntax             string            `json:"vendor_syntax,omitempty"`
	RetrievedAt              string            `json:"retrieved_at,omitempty"`
	ExternalRevisionID       string            `json:"external_revision_id,omitempty"`
	SecretsMasked            bool              `json:"secrets_masked"`
	IncludesImplicitDefaults bool              `json:"includes_implicit_defaults,omitempty"`
	YangModels               []NcmYangModel    `json:"yang_models,omitempty"`
	ScopePaths               []NcmScopePath    `json:"scope_paths,omitempty"`
	Artifact                 NcmConfigArtifact `json:"artifact"`
}

// NcmDeviceLookup supplies alternative device resolution selectors when device_uid is omitted.
type NcmDeviceLookup struct {
	ExternalSource   string `json:"external_source,omitempty"`
	ExternalDeviceID string `json:"external_device_id,omitempty"`
	ManagementIP     string `json:"management_ip,omitempty"`
	Hostname         string `json:"hostname,omitempty"`
	Serial           string `json:"serial,omitempty"`
}

// NcmYangModel identifies a YANG module governing a structured config payload.
type NcmYangModel struct {
	Name         string `json:"name"`
	Organization string `json:"organization,omitempty"`
	Version      string `json:"version,omitempty"`
}

// NcmScopePath identifies a scoped gNMI path included in a scoped_gnmi snapshot.
type NcmScopePath struct {
	Origin string `json:"origin,omitempty"`
	Path   string `json:"path"`
}

// NcmConfigArtifact references the staged object created via the artifact streaming API.
type NcmConfigArtifact struct {
	ObjectKey   string `json:"object_key"`
	SHA256      string `json:"sha256"`
	SizeBytes   int64  `json:"size_bytes"`
	ContentType string `json:"content_type,omitempty"`
}

// NcmConfigCoverage summarizes target processing counts for a batch run.
type NcmConfigCoverage struct {
	TargetsDelivered int `json:"targets_delivered,omitempty"`
	TargetsSynced    int `json:"targets_synced,omitempty"`
	TargetsUnchanged int `json:"targets_unchanged,omitempty"`
	TargetsFailed    int `json:"targets_failed,omitempty"`
	TargetsSkipped   int `json:"targets_skipped,omitempty"`
	TargetsTruncated int `json:"targets_truncated,omitempty"`
}

// StageNcmConfigRequest carries metadata and the configuration body to stage as an artifact.
type StageNcmConfigRequest struct {
	DeviceUID                string
	DeviceLookup             *NcmDeviceLookup
	ConfigKind               NcmConfigKind
	ConfigFormat             NcmConfigFormat
	VendorSyntax             string
	RetrievedAt              string
	ExternalRevisionID       string
	SecretsMasked            bool
	IncludesImplicitDefaults bool
	YangModels               []NcmYangModel
	ScopePaths               []NcmScopePath
	ContentType              string
	Body                     []byte
}

// NewNcmConfigBatch returns an empty complete NCM config batch with a non-nil Entries slice.
func NewNcmConfigBatch() *NcmConfigBatch {
	return &NcmConfigBatch{
		Schema:   NcmConfigBatchSchemaV1,
		Complete: true,
		Entries:  []NcmConfigEntry{},
	}
}

// AddEntry appends a committed config entry to the batch.
func (b *NcmConfigBatch) AddEntry(entry NcmConfigEntry) {
	if b == nil {
		return
	}
	entry.DeviceLookup = cloneNcmDeviceLookup(entry.DeviceLookup)
	entry.YangModels = append([]NcmYangModel(nil), entry.YangModels...)
	entry.ScopePaths = append([]NcmScopePath(nil), entry.ScopePaths...)
	b.Entries = append(b.Entries, entry)
}

// MarkIncomplete marks the batch as partial while preserving already-committed entries.
func (b *NcmConfigBatch) MarkIncomplete() {
	if b == nil {
		return
	}
	b.Complete = false
}

// WithCoverage attaches target coverage counters to the batch and returns it.
func (b *NcmConfigBatch) WithCoverage(cov NcmConfigCoverage) *NcmConfigBatch {
	if b == nil {
		return nil
	}
	copied := cov
	b.Coverage = &copied
	return b
}

// SetNcmConfigBatch defaults or checks the schema and sets the kind and schema labels.
// It replaces r.Details with batch JSON so the agent can forward it unchanged.
func (r *Result) SetNcmConfigBatch(batch *NcmConfigBatch) error {
	if r == nil {
		return errNcmResultNil
	}
	if batch == nil {
		return errNcmBatchNil
	}

	normalized := *batch
	switch normalized.Schema {
	case "":
		normalized.Schema = NcmConfigBatchSchemaV1
	case NcmConfigBatchSchemaV1:
	default:
		return errNcmBatchInvalidSchema
	}

	encoded, err := json.Marshal(normalized)
	if err != nil {
		return err
	}

	r.Details = string(encoded)
	r.AddLabel("kind", NcmConfigResultKind)
	r.AddLabel("schema", NcmConfigBatchSchemaV1)
	return nil
}

// WithNcmConfigBatch attaches batch to r via SetNcmConfigBatch and returns r for chaining.
func (r *Result) WithNcmConfigBatch(batch *NcmConfigBatch) (*Result, error) {
	if err := r.SetNcmConfigBatch(batch); err != nil {
		return nil, err
	}
	return r, nil
}

// StageNcmConfig validates req, streams its body into a gateway-brokered artifact in
// 1 MiB chunks, and returns the resulting NcmConfigEntry referencing the committed object.
func StageNcmConfig(req StageNcmConfigRequest) (NcmConfigEntry, error) {
	return StageNcmConfigContext(context.Background(), req)
}

// StageNcmConfigContext validates req and stages its body with context preflight checks.
// Errors returned never contain bytes from the config body.
func StageNcmConfigContext(ctx context.Context, req StageNcmConfigRequest) (NcmConfigEntry, error) {
	if ctx != nil {
		if err := ctx.Err(); err != nil {
			return NcmConfigEntry{}, err
		}
	}

	prepared, err := validateNcmConfigRequest(req)
	if err != nil {
		return NcmConfigEntry{}, err
	}

	objectKey, err := generateNcmObjectKey(prepared.configKind)
	if err != nil {
		return NcmConfigEntry{}, err
	}
	totalSize := int64(len(prepared.body))

	stream, err := OpenArtifactStreamContext(ctx, ArtifactOpenRequest{
		ObjectKey:   objectKey,
		ContentType: prepared.contentType,
		SizeBytes:   totalSize,
	})
	if err != nil {
		return NcmConfigEntry{}, fmt.Errorf("ncm config artifact open failed: %w", err)
	}

	shaHex, err := streamNcmConfigBody(ctx, stream, prepared.body)
	if err != nil {
		_ = stream.Abort()
		return NcmConfigEntry{}, err
	}

	committed, err := stream.CommitContext(ctx, ArtifactCommitRequest{
		SHA256:    shaHex,
		SizeBytes: totalSize,
	})
	if err != nil {
		_ = stream.Abort()
		return NcmConfigEntry{}, fmt.Errorf("ncm config artifact commit failed: %w", err)
	}

	artifact := buildNcmConfigArtifact(committed, objectKey, shaHex, totalSize, prepared.contentType)
	if !strings.EqualFold(artifact.SHA256, shaHex) {
		return NcmConfigEntry{}, errNcmDigestMismatch
	}

	entry := NcmConfigEntry{
		DeviceUID:                prepared.deviceUID,
		DeviceLookup:             prepared.deviceLookup,
		ConfigKind:               prepared.configKind,
		ConfigFormat:             prepared.configFormat,
		VendorSyntax:             prepared.vendorSyntax,
		RetrievedAt:              prepared.retrievedAt,
		ExternalRevisionID:       prepared.externalRevisionID,
		SecretsMasked:            req.SecretsMasked,
		IncludesImplicitDefaults: req.IncludesImplicitDefaults,
		YangModels:               append([]NcmYangModel(nil), req.YangModels...),
		ScopePaths:               append([]NcmScopePath(nil), req.ScopePaths...),
		Artifact:                 artifact,
	}
	return entry, nil
}

type validatedNcmConfigRequest struct {
	deviceUID          string
	deviceLookup       *NcmDeviceLookup
	configKind         NcmConfigKind
	configFormat       NcmConfigFormat
	vendorSyntax       string
	retrievedAt        string
	externalRevisionID string
	contentType        string
	body               []byte
}

func validateNcmConfigRequest(req StageNcmConfigRequest) (validatedNcmConfigRequest, error) {
	kind := NcmConfigKind(strings.TrimSpace(string(req.ConfigKind)))
	if kind != NcmConfigKindRunning && kind != NcmConfigKindStartup && kind != NcmConfigKindScopedGNMI {
		return validatedNcmConfigRequest{}, errNcmInvalidConfigKind
	}
	format := NcmConfigFormat(strings.TrimSpace(string(req.ConfigFormat)))
	if format == "" {
		format = NcmConfigFormatCLIText
	}
	if !isValidNcmConfigFormat(format) {
		return validatedNcmConfigRequest{}, errNcmInvalidConfigFormat
	}
	deviceUID := strings.TrimSpace(req.DeviceUID)
	lookup := normalizeNcmDeviceLookup(req.DeviceLookup)
	if deviceUID == "" && !lookup.hasSelector() {
		return validatedNcmConfigRequest{}, errNcmMissingTarget
	}
	if err := validateNcmBody(req.Body); err != nil {
		return validatedNcmConfigRequest{}, err
	}
	retrievedAt := strings.TrimSpace(req.RetrievedAt)
	if retrievedAt != "" {
		if _, err := time.Parse(time.RFC3339Nano, retrievedAt); err != nil {
			return validatedNcmConfigRequest{}, errNcmInvalidRetrievedAt
		}
	}
	contentType := strings.TrimSpace(req.ContentType)
	if contentType == "" {
		contentType = defaultNcmContentType(format)
	}
	return validatedNcmConfigRequest{
		deviceUID:          deviceUID,
		deviceLookup:       lookup,
		configKind:         kind,
		configFormat:       format,
		vendorSyntax:       strings.TrimSpace(req.VendorSyntax),
		retrievedAt:        retrievedAt,
		externalRevisionID: strings.TrimSpace(req.ExternalRevisionID),
		contentType:        contentType,
		body:               req.Body,
	}, nil
}

func validateNcmBody(body []byte) error {
	if len(body) == 0 {
		return errNcmBodyEmpty
	}
	if len(body) > MaxNcmConfigBytes {
		return errNcmBodyTooLarge
	}
	if !utf8.Valid(body) {
		return errNcmBodyInvalidUTF8
	}
	return nil
}

func (l *NcmDeviceLookup) hasSelector() bool {
	if l == nil {
		return false
	}
	return (l.ExternalSource != "" && l.ExternalDeviceID != "") ||
		l.ManagementIP != "" ||
		l.Hostname != "" ||
		l.Serial != ""
}

func cloneNcmDeviceLookup(lookup *NcmDeviceLookup) *NcmDeviceLookup {
	if lookup == nil {
		return nil
	}
	copied := *lookup
	return &copied
}

func normalizeNcmDeviceLookup(lookup *NcmDeviceLookup) *NcmDeviceLookup {
	if lookup == nil {
		return nil
	}
	n := NcmDeviceLookup{
		ExternalSource:   strings.TrimSpace(lookup.ExternalSource),
		ExternalDeviceID: strings.TrimSpace(lookup.ExternalDeviceID),
		ManagementIP:     strings.TrimSpace(lookup.ManagementIP),
		Hostname:         strings.TrimSpace(lookup.Hostname),
		Serial:           strings.TrimSpace(lookup.Serial),
	}
	if n.ExternalSource == "" && n.ExternalDeviceID == "" && n.ManagementIP == "" && n.Hostname == "" && n.Serial == "" {
		return nil
	}
	return &n
}

func isValidNcmConfigFormat(format NcmConfigFormat) bool {
	switch format {
	case NcmConfigFormatCLIText, NcmConfigFormatYangJSONIETF, NcmConfigFormatYangJSON, NcmConfigFormatYangXML:
		return true
	default:
		return false
	}
}

func defaultNcmContentType(format NcmConfigFormat) string {
	switch format {
	case NcmConfigFormatYangJSONIETF, NcmConfigFormatYangJSON:
		return ncmContentTypeJSON
	case NcmConfigFormatYangXML:
		return ncmContentTypeXML
	case NcmConfigFormatCLIText:
		return ncmContentTypeText
	default:
		return ncmContentTypeText
	}
}

func generateNcmObjectKey(kind NcmConfigKind) (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("ncm config object key generation failed: %w", err)
	}
	return ncmObjectKeyPrefix + "/" + string(kind) + "/" + hex.EncodeToString(raw[:]), nil
}

func streamNcmConfigBody(ctx context.Context, stream *ArtifactStream, body []byte) (string, error) {
	hasher := sha256.New()
	var (
		offset int
		index  int64
	)
	for offset < len(body) {
		end := min(offset+NcmConfigChunkBytes, len(body))
		chunk := body[offset:end]
		meta := ArtifactWriteMetadata{Index: index, Final: end == len(body)}
		_, _ = hasher.Write(chunk)
		written, err := stream.WriteChunk(ctx, meta, chunk)
		if err != nil {
			return "", fmt.Errorf("ncm config chunk %d write failed: %w", index, err)
		}
		if written != len(chunk) {
			return "", fmt.Errorf("ncm config chunk %d write failed: %w", index, errNcmShortWrite)
		}
		offset = end
		index++
	}
	return hex.EncodeToString(hasher.Sum(nil)), nil
}

func buildNcmConfigArtifact(committed *ArtifactCommitResponse, objectKey, shaHex string, totalSize int64, contentType string) NcmConfigArtifact {
	a := NcmConfigArtifact{ObjectKey: objectKey, SHA256: shaHex, SizeBytes: totalSize, ContentType: contentType}
	if committed == nil {
		return a
	}
	if committed.ObjectKey != "" {
		a.ObjectKey = committed.ObjectKey
	}
	if committed.SHA256 != "" {
		a.SHA256 = strings.ToLower(committed.SHA256)
	}
	if committed.SizeBytes > 0 {
		a.SizeBytes = committed.SizeBytes
	}
	if committed.ContentType != "" {
		a.ContentType = committed.ContentType
	}
	return a
}
