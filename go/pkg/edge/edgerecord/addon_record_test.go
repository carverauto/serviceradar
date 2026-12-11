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
	"bytes"
	"crypto/sha256"
	"errors"
	"testing"

	"google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

func addonRecordFixture(payloadBytes int) *edgev1.AddonRecordV1 {
	return &edgev1.AddonRecordV1{
		AddonId:      "ref-addon",
		AddonVersion: "1.2.3",
		Instance:     "0190f3b2-7c1e-7a5d-9b3e-2f6a8c4d1e0f",
		Seq:          42,
		Payload:      bytes.Repeat([]byte{0x5a}, payloadBytes),
	}
}

func addonRecordEdgeRecord(t *testing.T, rec *edgev1.AddonRecordV1) *edgev1.EdgeRecordV1 {
	t.Helper()
	payload, err := proto.MarshalOptions{Deterministic: true}.Marshal(rec)
	if err != nil {
		t.Fatalf("proto.Marshal: %v", err)
	}
	sum := sha256.Sum256(payload)
	r := validRecord(t)
	r.OutputContract.ContractId = AddonRecordContractID
	r.OutputContract.ContractVersion = AddonRecordContractVersion
	r.Payload, r.PayloadSha256 = payload, sum[:]
	r.EncodedSize, r.UncompressedSize = uint32(len(payload)), uint32(len(payload))
	r.ProjectedRowCount, r.ProjectedWriteBytes = 1, uint64(len(payload))
	r.ProductionCapability = productionCap(t, r)
	reseal(r)
	return r
}

// The record must carry identities that are safe as a NATS subject token and
// as `:`-separated Nats-Msg-Id segments, and a payload of 1 byte to 256 KiB
// (262144 bytes, the record relay's published limit).
func TestValidateAddonRecordRecord(t *testing.T) {
	t.Parallel()
	cases := map[string]struct {
		edit func(*edgev1.AddonRecordV1)
		ok   bool
	}{
		"largest payload":           {edit: func(r *edgev1.AddonRecordV1) { r.Payload = bytes.Repeat([]byte{1}, 262144) }, ok: true},
		"one byte past the limit":   {edit: func(r *edgev1.AddonRecordV1) { r.Payload = bytes.Repeat([]byte{1}, 262145) }},
		"empty payload":             {edit: func(r *edgev1.AddonRecordV1) { r.Payload = nil }},
		"zero seq":                  {edit: func(r *edgev1.AddonRecordV1) { r.Seq = 0 }},
		"add-on ID with a dot":      {edit: func(r *edgev1.AddonRecordV1) { r.AddonId = "ref.addon" }},
		"add-on ID with a wildcard": {edit: func(r *edgev1.AddonRecordV1) { r.AddonId = "ref>" }},
		"instance with a separator": {edit: func(r *edgev1.AddonRecordV1) { r.Instance = "a:b" }},
		"missing version":           {edit: func(r *edgev1.AddonRecordV1) { r.AddonVersion = "" }},
		"version with a line break": {edit: func(r *edgev1.AddonRecordV1) { r.AddonVersion = "1.0\r\nX-Injected: 1" }},
		"pre-release version":       {edit: func(r *edgev1.AddonRecordV1) { r.AddonVersion = "1.0.0-rc.1+build.7" }, ok: true},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			rec := addonRecordFixture(16)
			tc.edit(rec)
			err := ValidateAddonRecordRecord(addonRecordEdgeRecord(t, rec))
			if tc.ok && err != nil {
				t.Fatalf("valid record refused: %v", err)
			}
			if !tc.ok && !errors.Is(err, ErrAddonRecord) {
				t.Fatalf("got %v, want ErrAddonRecord", err)
			}
		})
	}
}

func TestValidateAddonRecordRecordRequiresOneRowAtItsUncompressedCost(t *testing.T) {
	t.Parallel()
	for name, edit := range map[string]func(*edgev1.EdgeRecordV1){
		"two rows":           func(r *edgev1.EdgeRecordV1) { r.ProjectedRowCount = 2 },
		"understated writes": func(r *edgev1.EdgeRecordV1) { r.ProjectedWriteBytes-- },
	} {
		r := addonRecordEdgeRecord(t, addonRecordFixture(16))
		edit(r)
		r.ProductionCapability = productionCap(t, r)
		reseal(r)
		if err := ValidateAddonRecordRecord(r); !errors.Is(err, ErrAddonRecord) {
			t.Fatalf("%s: got %v, want ErrAddonRecord", name, err)
		}
	}
}

func TestValidateAddonRecordRecordRejectsSourceAuthorization(t *testing.T) {
	t.Parallel()
	r := addonRecordEdgeRecord(t, addonRecordFixture(16))
	ctx, scope := mustUUID(t), mustUUID(t)
	r.SourceAuthorization = &edgev1.EdgeSourceAuthorizationV1{
		Kind:       edgev1.EdgeSourceAuthorizationKind_EDGE_SOURCE_AUTHORIZATION_KIND_SCHEDULED_CHECK,
		Capability: sourceCap(t, r, ctx, scope, edgev1.EdgeSourceAuthorizationKind_EDGE_SOURCE_AUTHORIZATION_KIND_SCHEDULED_CHECK),
		ContextId:  ctx, ScopeId: scope, ScopeSha256: d32(0xAA),
	}
	reseal(r)
	if err := ValidateAddonRecordRecord(r); !errors.Is(err, ErrAddonRecordSourceAuthorization) {
		t.Fatalf("got %v, want ErrAddonRecordSourceAuthorization", err)
	}
}

// The SDK relays records up to its published limit, so the edge contract must
// carry exactly that limit: a smaller one would hold SDK-valid records forever.
func TestAddonRecordPayloadLimitMatchesSDK(t *testing.T) {
	if MaxAddonRecordPayloadBytes != addon.MaxAddonRecordPayloadBytes {
		t.Fatalf("edge contract limit %d != SDK limit %d", MaxAddonRecordPayloadBytes, addon.MaxAddonRecordPayloadBytes)
	}
}
