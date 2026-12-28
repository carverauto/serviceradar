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

package agent

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"strings"
	"time"

	sraddon "github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/carverauto/serviceradar/go/pkg/bumblebee"
	"github.com/carverauto/serviceradar/go/pkg/telemetryfields"
	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

func (s *BumblebeeSpoolService) AddonTelemetryBatch(status *proto.StatusResponse) (string, *addonpb.TelemetryBatch) {
	if status == nil || !status.Available || len(status.Message) == 0 {
		return "", nil
	}

	var payload bumblebee.ScanPayload
	dec := json.NewDecoder(bytes.NewReader(status.Message))
	dec.UseNumber()
	if err := dec.Decode(&payload); err != nil || dec.Decode(new(any)) != io.EOF {
		return "", nil
	}
	if payload.State == bumblebeeStateNotScanned || payload.RunID == "" {
		return "", nil
	}

	key := strings.Join([]string{
		payload.RunID,
		payload.State,
		payload.CoverageState,
		fmt.Sprint(len(payload.Findings)),
	}, "|")

	s.telemetryMu.Lock()
	if key == s.lastTelemetryKey {
		s.telemetryMu.Unlock()
		return "", nil
	}
	s.lastTelemetryKey = key
	s.telemetryMu.Unlock()

	records := s.bumblebeeTelemetryRecords(payload)
	if len(records) == 0 {
		return "", nil
	}

	return bumblebeeTelemetryProducerID, &addonpb.TelemetryBatch{
		Source: &addonpb.TelemetrySource{
			SourceType:     bumblebeeTelemetryProducerID,
			SourceInstance: bumblebeeFirstNonEmpty(payload.AgentID, s.agentID, "agent"),
		},
		Records: records,
		Counters: &addonpb.TelemetryCounters{
			Received: uint64(len(records)),
			Emitted:  uint64(len(records)),
		},
	}
}

func (s *BumblebeeSpoolService) bumblebeeTelemetryRecords(payload bumblebee.ScanPayload) []*addonpb.TelemetryRecord {
	records := make([]*addonpb.TelemetryRecord, 0, 1+len(payload.Findings))
	if record := s.bumblebeeScanTelemetryRecord(payload); record != nil {
		records = append(records, record)
	}
	for _, finding := range payload.Findings {
		if record := s.bumblebeeFindingTelemetryRecord(payload, finding); record != nil {
			records = append(records, record)
		}
	}
	return records
}

func (s *BumblebeeSpoolService) bumblebeeScanTelemetryRecord(payload bumblebee.ScanPayload) *addonpb.TelemetryRecord {
	eventTime := payload.LastScanAt
	if eventTime.IsZero() {
		eventTime = time.Now().UTC()
	}
	eventTimeNano := eventTime.UnixNano()
	observedTimeNano := time.Now().UTC().UnixNano()
	eventID := bumblebeeDeterministicUUID("scan:" + payload.RunID)
	activityID := bumblebeeScanActivityID(payload)

	event := map[string]any{
		"id":            eventID,
		"time":          eventTimeNano,
		"class_uid":     ocsfClassScanActivity,
		"category_uid":  ocsfCategoryApplicationActivity,
		"type_uid":      ocsfTypeUID(ocsfClassScanActivity, activityID),
		"activity_id":   activityID,
		"activity_name": bumblebeeScanActivityName(activityID),
		"severity_id":   bumblebeeSeverityID(payload),
		"severity":      bumblebeeSeverityName(bumblebeeSeverityID(payload)),
		"status_id":     bumblebeeStatusID(payload),
		"status":        bumblebeeStatusName(bumblebeeStatusID(payload)),
		"status_code":   "bumblebee_scan_" + normalizedToken(payload.State, "unknown"),
		"message":       bumblebeeScanMessage(payload, s.agentID),
		"log_name":      "bumblebee.scan",
		"log_provider":  bumblebeeFirstNonEmpty(payload.AgentID, s.agentID, "agent"),
		"metadata": map[string]any{
			"product": map[string]any{
				"name":        "ServiceRadar Bumblebee Add-on",
				"vendor_name": "Carver Automation",
			},
			"service_radar": bumblebeeServiceRadarMetadata(payload, "scan_activity"),
			"version":       ocsfSchemaVersionDev,
		},
		"actor":             map[string]any{},
		"device":            bumblebeeDeviceObject(payload, s.agentID),
		"scan":              bumblebeeScanObject(payload),
		"end_time":          eventTimeNano,
		"total":             payload.AttemptedRootCount,
		"num_detections":    len(payload.Findings),
		"num_skipped_items": payload.SkippedRootCount,
		"unmapped":          bumblebeeEventUnmapped(payload),
	}

	data, ok := telemetryfields.Marshal(event)
	if !ok {
		return nil
	}

	return sraddon.AttachSignalSchemaRef(&addonpb.TelemetryRecord{
		EventId:              eventID,
		ObservedTimeUnixNano: observedTimeNano,
		EventTimeUnixNano:    eventTimeNano,
		PayloadKind:          addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
		Payload:              data,
		Metadata:             map[string]string{fieldsCodecKey: fieldsCodec},
	}, sraddon.SignalSchemaRef{
		ProducerID:             bumblebeeTelemetryProducerID,
		ProducerVersion:        payload.ScannerVersion,
		SchemaID:               "ocsf.scan_activity",
		SchemaVersion:          "1.0.0",
		DisplayContractID:      bumblebeeScanActivityDisplayContractID,
		DisplayContractVersion: bumblebeeScanActivityDisplayContractVer,
		SignalType:             "event",
		PayloadKind:            "ocsf_event",
	})
}

func (s *BumblebeeSpoolService) bumblebeeFindingTelemetryRecord(payload bumblebee.ScanPayload, finding bumblebee.Finding) *addonpb.TelemetryRecord {
	eventTime := payload.LastScanAt
	if eventTime.IsZero() {
		eventTime = time.Now().UTC()
	}
	eventTimeNano := eventTime.UnixNano()
	observedTimeNano := time.Now().UTC().UnixNano()
	findingID := bumblebeeFirstNonEmpty(finding.FindingID, finding.ID, finding.CatalogID, finding.PackageName)
	if strings.TrimSpace(findingID) == "" {
		return nil
	}
	eventID := bumblebeeDeterministicUUID(strings.Join([]string{"finding", payload.RunID, findingID}, ":"))
	severityID := bumblebeeFindingSeverityID(finding)

	event := map[string]any{
		"id":            eventID,
		"time":          eventTimeNano,
		"class_uid":     ocsfClassApplicationSecurityPosture,
		"category_uid":  ocsfCategoryFindings,
		"type_uid":      ocsfTypeUID(ocsfClassApplicationSecurityPosture, ocsfActivityFindingCreate),
		"activity_id":   ocsfActivityFindingCreate,
		"activity_name": "Create",
		"severity_id":   severityID,
		"severity":      bumblebeeSeverityName(severityID),
		"status_id":     ocsfStatusSuccess,
		"status":        "Active",
		"status_code":   "bumblebee_finding_active",
		"message":       bumblebeeFindingMessage(payload, finding),
		"log_name":      "bumblebee.finding",
		"log_provider":  bumblebeeFirstNonEmpty(payload.AgentID, s.agentID, "agent"),
		"metadata": map[string]any{
			"product": map[string]any{
				"name":        "ServiceRadar Bumblebee Add-on",
				"vendor_name": "Carver Automation",
			},
			"service_radar": bumblebeeServiceRadarMetadata(payload, "application_security_posture_finding"),
			"version":       ocsfSchemaVersionDev,
		},
		"device":       bumblebeeDeviceObject(payload, s.agentID),
		"finding_info": bumblebeeFindingInfo(finding, findingID),
		"resources":    []any{bumblebeeFindingResource(finding)},
		"evidences":    []any{bumblebeeFindingEvidence(finding)},
		"observables":  bumblebeeFindingObservables(finding),
		"unmapped":     bumblebeeFindingUnmapped(payload, finding),
	}

	data, ok := telemetryfields.Marshal(event)
	if !ok {
		return nil
	}

	return sraddon.AttachSignalSchemaRef(&addonpb.TelemetryRecord{
		EventId:              eventID,
		ObservedTimeUnixNano: observedTimeNano,
		EventTimeUnixNano:    eventTimeNano,
		PayloadKind:          addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
		Payload:              data,
		Metadata:             map[string]string{fieldsCodecKey: fieldsCodec},
	}, sraddon.SignalSchemaRef{
		ProducerID:             bumblebeeTelemetryProducerID,
		ProducerVersion:        payload.ScannerVersion,
		SchemaID:               "ocsf.application_security_posture_finding",
		SchemaVersion:          "1.0.0",
		DisplayContractID:      bumblebeeFindingDisplayContractID,
		DisplayContractVersion: bumblebeeFindingDisplayContractVersion,
		SignalType:             "event",
		PayloadKind:            "ocsf_event",
	})
}
