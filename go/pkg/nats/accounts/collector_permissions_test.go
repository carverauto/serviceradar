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

package accounts

import (
	"errors"
	"slices"
	"testing"

	"github.com/nats-io/jwt/v2"
)

func TestGenerateUserCredentials_DownloadableCollectorGrants(t *testing.T) {
	accountSeed := createTestAccount(t)
	edgeDomain := "edge_00000000000040008000000000000042"

	cases := []struct {
		name           string
		publishAllow   []string
		subscribeAllow []string
	}{
		{
			name: "flowgger-hub",
			publishAllow: []string{
				"logs.normalized.syslog",
				"$JS.API.STREAM.INFO.events",
				"$JS.API.STREAM.CREATE.events",
				"$JS.API.STREAM.UPDATE.events",
				"$JS.API.STREAM.INFO.KV_serviceradar-zen-rules",
				"$JS.API.DIRECT.GET.KV_serviceradar-zen-rules.>",
				"$JS.API.CONSUMER.CREATE.KV_serviceradar-zen-rules",
				"$JS.API.CONSUMER.CREATE.KV_serviceradar-zen-rules.>",
				"$JS.API.CONSUMER.DELETE.KV_serviceradar-zen-rules.>",
				"$JS.FC.KV_serviceradar-zen-rules.>",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name: "flowgger-edge",
			publishAllow: []string{
				"logs.normalized.syslog",
				"$JS." + edgeDomain + ".API.STREAM.INFO.events",
				"$JS." + edgeDomain + ".API.STREAM.CREATE.events",
				"$JS." + edgeDomain + ".API.STREAM.UPDATE.events",
				"$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules",
				"$JS.hub.API.DIRECT.GET.KV_serviceradar-zen-rules.>",
				"$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules",
				"$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules.>",
				"$JS.hub.API.CONSUMER.DELETE.KV_serviceradar-zen-rules.>",
				"$JS.FC.KV_serviceradar-zen-rules.>",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name: "otel-hub",
			publishAllow: []string{
				"otel.traces.>",
				"otel.metrics.>",
				"logs.otel",
				"$JS.API.STREAM.INFO.events",
				"$JS.API.STREAM.CREATE.events",
				"$JS.API.STREAM.UPDATE.events",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name: "otel-edge",
			publishAllow: []string{
				"otel.traces.>",
				"otel.metrics.>",
				"logs.otel",
				"$JS." + edgeDomain + ".API.STREAM.INFO.events",
				"$JS." + edgeDomain + ".API.STREAM.CREATE.events",
				"$JS." + edgeDomain + ".API.STREAM.UPDATE.events",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name: "netflow-hub",
			publishAllow: []string{
				"flows.raw.netflow",
				"$JS.API.STREAM.INFO.events",
				"$JS.API.STREAM.INFO.flows",
				"$JS.API.STREAM.CREATE.flows",
				"$JS.API.STREAM.UPDATE.flows",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name: "netflow-edge",
			publishAllow: []string{
				"flows.raw.netflow",
				"$JS." + edgeDomain + ".API.STREAM.INFO.events",
				"$JS." + edgeDomain + ".API.STREAM.INFO.flows",
				"$JS." + edgeDomain + ".API.STREAM.CREATE.flows",
				"$JS." + edgeDomain + ".API.STREAM.UPDATE.flows",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name: "sflow-hub",
			publishAllow: []string{
				"flows.raw.sflow",
				"$JS.API.STREAM.INFO.events",
				"$JS.API.STREAM.INFO.flows",
				"$JS.API.STREAM.CREATE.flows",
				"$JS.API.STREAM.UPDATE.flows",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name: "sflow-edge",
			publishAllow: []string{
				"flows.raw.sflow",
				"$JS." + edgeDomain + ".API.STREAM.INFO.events",
				"$JS." + edgeDomain + ".API.STREAM.INFO.flows",
				"$JS." + edgeDomain + ".API.STREAM.CREATE.flows",
				"$JS." + edgeDomain + ".API.STREAM.UPDATE.flows",
			},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name:           "trapd",
			publishAllow:   []string{"traps.snmp.v1.default.*", "metrics.trapd.*"},
			subscribeAllow: []string{"_INBOX.>"},
		},
		{
			name:           "falcosidekick",
			publishAllow:   []string{"events.falco.>"},
			subscribeAllow: nil,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			creds, err := GenerateUserCredentials(
				"platform",
				accountSeed,
				"collector-"+tc.name,
				CredentialTypeCollector,
				&UserPermissions{
					PublishAllow:   tc.publishAllow,
					SubscribeAllow: tc.subscribeAllow,
				},
				0,
			)
			if err != nil {
				t.Fatalf("GenerateUserCredentials(%s) unexpected error: %v", tc.name, err)
			}

			claims, err := jwt.DecodeUserClaims(creds.UserJWT)
			if err != nil {
				t.Fatalf("jwt.DecodeUserClaims(%s): %v", tc.name, err)
			}
			if !slices.Equal([]string(claims.Pub.Allow), tc.publishAllow) {
				t.Errorf("Pub.Allow = %v, want %v", claims.Pub.Allow, tc.publishAllow)
			}
			if tc.subscribeAllow != nil && !slices.Equal([]string(claims.Sub.Allow), tc.subscribeAllow) {
				t.Errorf("Sub.Allow = %v, want %v", claims.Sub.Allow, tc.subscribeAllow)
			}
		})
	}
}

func TestGenerateUserCredentials_RejectsUnauthorizedCollectorJetStreamSubjects(t *testing.T) {
	accountSeed := createTestAccount(t)

	rejectedPublish := []string{
		"$JS.*.API.STREAM.INFO.SNMP_TRAPS",
		"$JS.*.API.STREAM.CREATE.SNMP_TRAPS",
		"$JS.API.STREAM.INFO.SNMP_TRAPS",
		"$JS.API.STREAM.CREATE.SNMP_TRAPS",
		"$JS.edge_site1.API.STREAM.CREATE.SNMP_TRAPS",
		"$JS.*.API.STREAM.INFO.events",
		"$JS.API.>",
		"$JS.*.API.>",
		"$JS.API.STREAM.DELETE.events",
		"$JS.API.STREAM.PURGE.events",
		"$JS.API.STREAM.DELETE.flows",
		"$JS.hub.API.STREAM.CREATE.events",
		"$JS.edge_site1.API.STREAM.INFO.KV_serviceradar-zen-rules",
		"$JS.edge_site1.extra.API.STREAM.INFO.events",
		"$JS.edge_.API.STREAM.INFO.events",
		"$JS.edge_test-only.API.STREAM.INFO.events",
		"$JS.edge_0000000000004000800000000000004.API.STREAM.CREATE.events",
		"$JS.edge_000000000000400080000000000000420.API.STREAM.UPDATE.flows",
		"$JS.edge_0000000000004000800000000000004A.API.STREAM.INFO.flows",
		"$JS.edge_0000000000004000800000000000004g.API.STREAM.INFO.flows",
		"$JS.edge_00000000000040008000000000000042.API.>",
		"$JS.S.>",
		"$JSC.R.>",
		"$JS.FC.>",
		"$SYS.>",
	}

	for _, subject := range rejectedPublish {
		t.Run("publish/"+subject, func(t *testing.T) {
			_, err := GenerateUserCredentials(
				"platform",
				accountSeed,
				"bad-collector",
				CredentialTypeCollector,
				&UserPermissions{PublishAllow: []string{subject}, SubscribeAllow: []string{"_INBOX.>"}},
				0,
			)
			if !errors.Is(err, ErrSubjectOutOfScope) {
				t.Fatalf("expected ErrSubjectOutOfScope for publish %q, got %v", subject, err)
			}
		})
	}

	const (
		edgeA = "edge_00000000000040008000000000000042"
		edgeB = "edge_00000000000040008000000000000043"
	)
	mixedDomainPublish := []struct {
		name     string
		subjects []string
	}{
		{
			name: "two-edge-domains-events",
			subjects: []string{
				"$JS." + edgeA + ".API.STREAM.INFO.events",
				"$JS." + edgeB + ".API.STREAM.UPDATE.events",
			},
		},
		{
			name: "two-edge-domains-events-and-flows",
			subjects: []string{
				"$JS." + edgeA + ".API.STREAM.INFO.events",
				"$JS." + edgeB + ".API.STREAM.CREATE.flows",
			},
		},
		{
			name: "edge-and-default-stream",
			subjects: []string{
				"$JS." + edgeA + ".API.STREAM.INFO.events",
				"$JS.API.STREAM.UPDATE.events",
			},
		},
		{
			name: "edge-stream-and-default-rules",
			subjects: []string{
				"$JS." + edgeA + ".API.STREAM.INFO.events",
				"$JS.API.STREAM.INFO.KV_serviceradar-zen-rules",
			},
		},
		{
			name: "default-stream-and-hub-rules",
			subjects: []string{
				"$JS.API.STREAM.INFO.events",
				"$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules",
			},
		},
	}

	for _, tc := range mixedDomainPublish {
		t.Run("mixed/"+tc.name, func(t *testing.T) {
			_, err := GenerateUserCredentials(
				"platform",
				accountSeed,
				"bad-collector-mixed",
				CredentialTypeCollector,
				&UserPermissions{PublishAllow: tc.subjects, SubscribeAllow: []string{"_INBOX.>"}},
				0,
			)
			if !errors.Is(err, ErrSubjectOutOfScope) {
				t.Fatalf("expected ErrSubjectOutOfScope for mixed publish %v, got %v", tc.subjects, err)
			}
		})
	}

	rejectedSubscribe := []string{
		"$JS.API.STREAM.INFO.events",
		"$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules",
		"$JS.FC.KV_serviceradar-zen-rules.>",
	}

	for _, subject := range rejectedSubscribe {
		t.Run("subscribe/"+subject, func(t *testing.T) {
			_, err := GenerateUserCredentials(
				"platform",
				accountSeed,
				"bad-collector-sub",
				CredentialTypeCollector,
				&UserPermissions{PublishAllow: []string{"logs.normalized.syslog"}, SubscribeAllow: []string{subject}},
				0,
			)
			if !errors.Is(err, ErrSubjectOutOfScope) {
				t.Fatalf("expected ErrSubjectOutOfScope for subscribe %q, got %v", subject, err)
			}
		})
	}
}

const leafDomain = "edge_00000000000040008000000000000042"

// The same upstream contract generated by ManagedComponentNatsPermissions.
func leafLinkPermissions() *UserPermissions {
	allow := []string{
		"$JS." + leafDomain + ".API.>",
		"$JS.S.>", "$JSC.R.>", "$JS.FC.>", "$JS.ACK.>", "_INBOX.>", "serviceradar.control.>",
		"$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules",
		"$JS.hub.API.DIRECT.GET.KV_serviceradar-zen-rules.>",
		"$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules",
		"$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules.>",
		"$JS.hub.API.CONSUMER.DELETE.KV_serviceradar-zen-rules.>",
	}
	deny := []string{"logs.>", "otel.>", "flows.raw.>", "traps.snmp.>", "arancini.>", "events.>", "metrics.>"}
	return &UserPermissions{PublishAllow: allow, SubscribeAllow: slices.Clone(allow), PublishDeny: deny, SubscribeDeny: slices.Clone(deny)}
}

func TestLeafCredentialScope(t *testing.T) {
	accountSeed := createTestAccount(t)
	p := leafLinkPermissions()
	creds, err := GenerateUserCredentials("platform", accountSeed, "leaf-example", CredentialTypeService, p, 0)
	if err != nil {
		t.Fatal(err)
	}
	claims, err := jwt.DecodeUserClaims(creds.UserJWT)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal([]string(claims.Pub.Allow), p.PublishAllow) || !slices.Equal([]string(claims.Sub.Allow), p.SubscribeAllow) ||
		!slices.Equal([]string(claims.Pub.Deny), p.PublishDeny) || !slices.Equal([]string(claims.Sub.Deny), p.SubscribeDeny) {
		t.Fatal("leaf link allow/deny grants changed during signing")
	}
	for _, subject := range []string{
		"$JS.hub.API.>", "$JS.hub.API.STREAM.DELETE.KV_serviceradar-zen-rules",
		"$JS.*.API.>", "$JS.edge_demo.API.>", "$JS.edge_00000000000040008000000000000043.API.>",
	} {
		for _, side := range []string{"publish", "subscribe"} {
			p := leafLinkPermissions()
			if side == "publish" {
				p.PublishAllow = append(p.PublishAllow, subject)
			} else {
				p.SubscribeAllow = append(p.SubscribeAllow, subject)
			}
			_, err := GenerateUserCredentials("platform", accountSeed, "leaf-example", CredentialTypeService, p, 0)
			if !errors.Is(err, ErrSubjectOutOfScope) {
				t.Errorf("additional leaf grant %s %s: %v", side, subject, err)
			}
		}
	}
}
