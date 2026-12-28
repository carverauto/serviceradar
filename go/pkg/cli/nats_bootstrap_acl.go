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

package cli

import (
	"fmt"
	"slices"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/nats/accounts"
)

// Sentinel errors for per-agent / per-partition credential generation. These
// satisfy err113 by giving callers stable wrap targets to inspect with
// errors.Is rather than matching dynamic error strings.
func generateSystemCreds(systemAccountSeed string, userName string) (string, error) {
	if strings.TrimSpace(systemAccountSeed) == "" {
		return "", errSystemAccountSeedReq
	}

	if userName == "" {
		userName = defaultSystemUser
	}

	permissions := &accounts.UserPermissions{
		PublishAllow:   []string{"$SYS.REQ.ACCOUNT.*.CLAIMS.UPDATE"},
		SubscribeAllow: []string{"_INBOX.>"},
		AllowResponses: true,
		MaxResponses:   10,
	}

	creds, err := accounts.GenerateUserCredentials(
		"SYS",
		systemAccountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		0,
	)
	if err != nil {
		return "", err
	}

	return creds.CredsFileContent, nil
}

func generatePlatformAccount(
	operatorSeed string,
	operatorName string,
	accountName string,
	systemAccountPublicKey string,
	userName string,
	sizing *accounts.JetStreamSizing,
) (*accounts.AccountResult, string, error) {
	if strings.TrimSpace(operatorName) == "" {
		operatorName = defaultNATSOperatorName
	}

	cfg := &accounts.OperatorConfig{
		Name:                   operatorName,
		OperatorSeed:           operatorSeed,
		SystemAccountPublicKey: systemAccountPublicKey,
	}

	operator, err := accounts.NewOperator(cfg)
	if err != nil {
		return nil, "", err
	}

	// The single-tenant platform account must NOT apply multi-tenant
	// namespace subject mappings (e.g. logs.> -> platform.logs.>):
	// JetStream streams and EventWriter bind to canonical unprefixed
	// subjects, and NATS evaluates user ACLs against the mapped subject.
	signer := accounts.NewAccountSigner(operator).
		WithJetStreamSizing(sizing).
		WithoutDefaultSubjectMappings()

	account, err := signer.CreateAccount(accountName, nil, nil, nil)
	if err != nil {
		return nil, "", err
	}

	// Subject-scoping model (B-5): the platform-services credential is the
	// shared core/admin identity used by ServiceRadar control-plane
	// components, gateway, datasvc, and non-flow collectors in Compose and
	// local NATS bootstrap installs. It needs broad read access on flow.>
	// and flows.raw.> and publish/subscribe access on canonical platform
	// telemetry, event, KV, and object-store subjects. This credential must
	// NOT publish raw host-slice telemetry (flow.host-slice.>), must NOT
	// publish pre-normalized log batches (logs.normalized.>), and must NOT
	// touch $SYS.> (system-account exclusive).
	//
	// Per-agent credentials (per-host flow-collector JWTs) should be issued
	// with GenerateAgentFlowCollectorCreds, which scopes publish to a
	// single flow.host-slice.<agent_id> subject.
	platformSubjects := []string{
		"flow.attributed.>",
		"flow.raw.>",
		"flows.raw.>",
		"flows.*.processed",
		"flows.attribution.observations",
		"logs.>",
		"live.logs.>",
		"events.>",
		"config.>",
		"otel.>",
		"metrics.>",
		"serviceradar.telemetry_writer.health.>",
		"serviceradar.telemetry_writer.heartbeat_delivery",
		"serviceradar.telemetry_writer.seasonal",
		"notify.v1.>",
		"state.v1.>",
		"alerts.candidates.v1.>",
		"$O.SERVICERADAR_WRITER_PAYLOADS.>",
		"telemetry.>",
		"availability.transitions.>",
		"mtr.results.>",
		"scans.results.>",
		"signals.analytics.>",
		"notifications.>",
		"rum.beacons.>",
		"pdns.ocsf",
		"pdns.ocsf.>",
		"arancini.>",
		"siem.events.>",
		"falco.>",
		"trivy.report.>",
		"inventory.k8s.>",
		"addons.records.>",
		"vulnerability.assessment.transitions.>",
		"exposure.>",
		"serviceradar.horizon.>",
		"$KV.>",
		"$JS.API.>",
		"$JS.ACK.>",
		// Object stores for platform buckets (plugins, datasvc objects,
		// FieldSurvey artifacts, threat-intel raw payloads). PUTs publish
		// chunks to $O.<bucket>.C.<nuid> and metadata to $O.<bucket>.M.<key>;
		// GETs subscribe to the same subjects.
		"$O.serviceradar_plugins.>",
		"$O.serviceradar-objects.>",
		"$O.serviceradar_fieldsurvey.>",
		"$O.serviceradar_threat_intel.>",
		"_INBOX.>",
	}
	permissions := &accounts.UserPermissions{
		PublishAllow: slices.Concat(platformSubjects, []string{
			// Large-object PUTs reply to JetStream flow-control.
			"$JS.FC.OBJ_SERVICERADAR_WRITER_PAYLOADS.>",
			"$JS.FC.KV_SERVICERADAR_WRITER_SNAPSHOTS.>",
			"$JS.FC.OBJ_serviceradar_plugins.>",
			"$JS.FC.OBJ_serviceradar-objects.>",
			"$JS.FC.OBJ_serviceradar_fieldsurvey.>",
			"$JS.FC.OBJ_serviceradar_threat_intel.>",
		}),
		PublishDeny:    []string{"$SYS.>", "logs.normalized.>"},
		SubscribeAllow: slices.Concat(platformSubjects, []string{"flow.host-slice.>"}),
		SubscribeDeny:  []string{"$SYS.>"},
		AllowResponses: true,
		MaxResponses:   1000,
	}

	if userName == "" {
		userName = defaultPlatformUser
	}

	creds, err := accounts.GenerateUserCredentials(
		accountName,
		account.AccountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		0,
	)
	if err != nil {
		return nil, "", err
	}

	return account, creds.CredsFileContent, nil
}

// GenerateAgentFlowCollectorCreds issues a NATS user JWT scoped to a single
// agent's host-slice subject. This is the B-5 building block for true
// per-agent NATS subject ACLs: each flow-collector instance receives a
// credential that can only publish to flow.host-slice.<agentID> (and the
// JetStream control / inbox subjects required to operate). Subscribing to
// any flow.* subject is denied, so a compromised agent cannot read peer
// telemetry.
//
// Callers should provision per-agent creds at agent enrollment and rotate
// them on the standard JWT expiration cadence. The accountSeed is the
// platform account's seed, typically held by core and never written to
// agent disk in cleartext.
func GenerateAgentFlowCollectorCreds(
	accountName string,
	accountSeed string,
	agentID string,
	expirationSeconds int64,
) (*accounts.UserCredentials, error) {
	if strings.TrimSpace(agentID) == "" {
		return nil, ErrAgentIDRequired
	}
	if !isSafeSubjectToken(agentID) {
		return nil, fmt.Errorf("%w: %q", ErrAgentIDInvalidSubject, agentID)
	}

	subject := "flow.host-slice." + agentID

	permissions := &accounts.UserPermissions{
		PublishAllow: append([]string{subject}, flowCollectorStreamPermissions()...),
		PublishDeny:  []string{"$SYS.>", "flow.attributed.>"},
		SubscribeAllow: []string{
			"_INBOX.>",
			"config.flow-collector." + agentID + ".>",
		},
		SubscribeDeny:  []string{"$SYS.>", "flow.host-slice.>", "flow.attributed.>"},
		AllowResponses: true,
		MaxResponses:   16,
	}

	userName := "flow-collector-" + agentID

	return accounts.GenerateUserCredentials(
		accountName,
		accountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		expirationSeconds,
	)
}

func generateFlowCollectorCreds(accountName string, accountSeed string) (*accounts.UserCredentials, error) {
	permissions := &accounts.UserPermissions{
		PublishAllow: append([]string{
			"flow.host-slice.>",
			"flow.raw.>",
			"flows.raw.>",
		}, flowCollectorStreamPermissions()...),
		PublishDeny:    []string{"$SYS.>", "flow.attributed.>"},
		SubscribeAllow: []string{"_INBOX.>", "config.flow-collector.>"},
		SubscribeDeny:  []string{"$SYS.>", "flow.host-slice.>", "flow.attributed.>"},
		AllowResponses: true,
		MaxResponses:   16,
	}

	return accounts.GenerateUserCredentials(
		accountName,
		accountSeed,
		"flow-collector",
		accounts.CredentialTypeService,
		permissions,
		0,
	)
}

func flowCollectorStreamPermissions() []string {
	return []string{
		"$JS.API.STREAM.INFO.flows",
		"$JS.API.STREAM.CREATE.flows",
		"$JS.API.STREAM.UPDATE.flows",
		"$JS.API.STREAM.INFO.events",
		"$JS.API.STREAM.UPDATE.events",
	}
}

// GeneratePartitionCoreCreds issues a NATS user JWT scoped to a single
// partition's core / control-plane identity.
//
// ServiceRadar runs one deployment per partition (see
// elixir/serviceradar_core/CLAUDE.md "Instance Isolation Model"); each
// core-elx process knows its own partition_id at boot from
// SERVICERADAR_OTX_PARTITION. Issuing a partition-scoped credential at
// deployment bootstrap binds NATS authority for that deployment's
// control-plane subjects.
//
// The permission shape:
//
//   - PublishAllow lists the control subjects core legitimately publishes
//     (flow.raw.>, flows.raw.>, logs.>, live.logs.>, events.>, config.>,
//     JetStream control, inboxes). Attributed-flow DB writes are
//     in-process/in-cluster and no longer publish/read back through
//     flow.attributed.*.
//   - PublishDeny holds $SYS.> (reserved for the system account on
//     every identity) and logs.normalized.>, whose batches only the log
//     collector may publish.
//   - SubscribeAllow lists the raw flow, log, event, config, JetStream,
//     and inbox subjects core consumes.
//   - SubscribeDeny denies $SYS.> for symmetry with other identities.
//
// Callers should provision per-partition core creds at deployment
// bootstrap and rotate them on the standard JWT expiration cadence.
// accountSeed is the platform account's seed, typically held by the
// bootstrap operator and never written to long-lived agent disk.
func GeneratePartitionCoreCreds(
	accountName string,
	accountSeed string,
	partitionID string,
	expirationSeconds int64,
) (*accounts.UserCredentials, error) {
	if strings.TrimSpace(partitionID) == "" {
		return nil, ErrPartitionIDRequired
	}
	if !isSafeSubjectToken(partitionID) {
		return nil, fmt.Errorf("%w: %q", ErrPartitionIDInvalidSubject, partitionID)
	}

	permissions := &accounts.UserPermissions{
		PublishAllow: []string{
			"flow.raw.>",
			"flows.raw.>",
			"logs.>",
			"live.logs.>",
			"events.>",
			"config.>",
			"$JS.API.>",
			"$JS.ACK.>",
			"_INBOX.>",
		},
		PublishDeny: []string{"$SYS.>", "logs.normalized.>"},
		SubscribeAllow: []string{
			"flow.raw.>",
			"flows.raw.>",
			"logs.>",
			"events.>",
			"config.>",
			"$JS.API.>",
			"$JS.ACK.>",
			"_INBOX.>",
		},
		SubscribeDeny:  []string{"$SYS.>"},
		AllowResponses: true,
		MaxResponses:   1000,
	}

	userName := "core-" + partitionID

	return accounts.GenerateUserCredentials(
		accountName,
		accountSeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		expirationSeconds,
	)
}

// isSafeSubjectToken mirrors the validation applied to host_slice agent_id
// values in rust/flow-collector/src/host_slice.rs so per-agent JWTs can
// only be issued for tokens that are safe to embed in a NATS subject.
func isSafeSubjectToken(token string) bool {
	if token == "" {
		return false
	}
	for _, r := range token {
		switch {
		case r >= 'a' && r <= 'z',
			r >= 'A' && r <= 'Z',
			r >= '0' && r <= '9',
			r == '-',
			r == '_':
			continue
		default:
			return false
		}
	}
	return true
}
