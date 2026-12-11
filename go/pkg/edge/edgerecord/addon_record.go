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

package edgerecord

import (
	"errors"
	"fmt"
	"regexp"

	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

const (
	// AddonRecordContractID is the standing-grant output contract for records
	// that native add-ons relay through the agent.
	AddonRecordContractID = "serviceradar.addon.record"
	// AddonRecordContractVersion is the v1 schema version of AddonRecordV1.
	AddonRecordContractVersion uint32 = 1
	// MaxAddonRecordPayloadBytes is the largest add-on record payload (256 KiB).
	MaxAddonRecordPayloadBytes = 256 * 1024
)

var (
	// ErrAddonRecord reports a malformed or out-of-contract AddonRecordV1.
	ErrAddonRecord = errors.New("edgerecord: invalid add-on record payload")
	// ErrAddonRecordSourceAuthorization reports an add-on record carrying source_authorization.
	ErrAddonRecordSourceAuthorization = errors.New("edgerecord: add-on record must not carry source authorization")

	// addonRecordToken matches an add-on ID or instance. Both become a NATS
	// subject token and a `:`-separated Nats-Msg-Id segment, so `.`, `*`, `>`,
	// `:` and whitespace are excluded.
	addonRecordToken = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]*$`)
	// addonRecordVersion matches a version that is safe as a NATS header value.
	addonRecordVersion = regexp.MustCompile(`^[0-9A-Za-z][0-9A-Za-z.+_-]*$`)
)

// ValidateAddonRecord enforces the AddonRecordV1 rules: a well-formed add-on
// ID, version and instance, a non-zero seq, and a payload of 1 byte to 256 KiB.
func ValidateAddonRecord(rec *edgev1.AddonRecordV1) error {
	if rec == nil {
		return fmt.Errorf("%w: nil record", ErrAddonRecord)
	}
	if err := ValidateAddonRecordIdentity(rec.GetAddonId(), rec.GetAddonVersion(), rec.GetInstance()); err != nil {
		return err
	}
	switch {
	case rec.GetSeq() == 0:
		return fmt.Errorf("%w: seq must be > 0", ErrAddonRecord)
	case len(rec.GetPayload()) == 0:
		return fmt.Errorf("%w: payload required", ErrAddonRecord)
	case len(rec.GetPayload()) > MaxAddonRecordPayloadBytes:
		return fmt.Errorf("%w: payload %d bytes exceeds %d", ErrAddonRecord, len(rec.GetPayload()), MaxAddonRecordPayloadBytes)
	}
	return nil
}

// ValidateAddonRecordIdentity checks the add-on identity the agent stamps on
// every record it relays for one add-on instance.
func ValidateAddonRecordIdentity(addonID, version, instance string) error {
	switch {
	case !addonRecordToken.MatchString(addonID):
		return fmt.Errorf("%w: addon_id %q", ErrAddonRecord, addonID)
	case !addonRecordVersion.MatchString(version):
		return fmt.Errorf("%w: addon_version %q", ErrAddonRecord, version)
	case !addonRecordToken.MatchString(instance):
		return fmt.Errorf("%w: instance %q", ErrAddonRecord, instance)
	}
	return nil
}

// ValidateAddonRecordRecord is ValidateAddonRecord composed with the
// standing-grant record checks. One record projects one row, and its write
// cost is its uncompressed size.
func ValidateAddonRecordRecord(r *edgev1.EdgeRecordV1) error {
	var rec edgev1.AddonRecordV1
	err := decodeStandingGrantRecord(
		r,
		contractRef{AddonRecordContractID, AddonRecordContractVersion},
		ErrAddonRecordSourceAuthorization,
		&rec,
	)
	if err != nil {
		return err
	}
	if err := ValidateAddonRecord(&rec); err != nil {
		return err
	}
	if r.GetProjectedRowCount() != 1 {
		return fmt.Errorf("%w: projected_row_count %d != 1", ErrAddonRecord, r.GetProjectedRowCount())
	}
	if r.GetProjectedWriteBytes() != uint64(r.GetUncompressedSize()) {
		return fmt.Errorf("%w: projected_write_bytes %d != uncompressed_size %d",
			ErrAddonRecord, r.GetProjectedWriteBytes(), r.GetUncompressedSize())
	}
	return nil
}
