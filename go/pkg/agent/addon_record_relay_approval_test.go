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

package agent

import (
	"errors"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	coreaddon "github.com/carverauto/serviceradar/go/pkg/addon"
	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

var errTestArtifactSignatureRejected = errors.New("artifact signature rejected")

// When a new assignment's artifact cannot be delivered, the agent keeps the
// last verified binary and configuration running. It does not keep a
// record-relay:v1 approval the new assignment no longer grants, so a failed
// rollout cannot keep a withdrawn record relay publishing; an approval the
// new assignment still grants is kept.
func TestCachedSidecarSpecKeepsOnlyTheRecordRelayApprovalStillGranted(t *testing.T) {
	cases := map[string]struct {
		approved []string
		want     []string
	}{
		"approval withdrawn": {
			approved: []string{coreaddon.CapabilityOtlpRelayV1},
			want:     []string{coreaddon.CapabilityOtlpRelayV1},
		},
		"approval kept": {
			approved: []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityOtlpRelayV1},
			want:     []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityOtlpRelayV1},
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			pl := &PushLoop{logger: logger.NewTestLogger()}
			pl.rememberAddonSpec(agentaddon.Spec{
				ID:           "ref-addon",
				Version:      "1.4.0",
				BinaryPath:   "/opt/ref-addon/1.4.0/ref-addon",
				Capabilities: []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityOtlpRelayV1},
			})
			next := &proto.AddonAssignmentConfig{
				AddonId:           "ref-addon",
				Version:           "1.5.0",
				Delivery:          addonDeliveryPushedArtifact,
				ArtifactObjectKey: "addons/ref-addon/1.5.0/ref-addon.tar.gz",
				Capabilities:      tc.approved,
			}
			now := time.Now()
			pl.recordAddonDeliveryFailure(next, errTestArtifactSignatureRejected, now)

			spec, ok, _ := pl.buildSidecarAddonSpec(t.Context(), next, next.GetDelivery(), now)
			require.True(t, ok)
			require.Equal(t, "/opt/ref-addon/1.4.0/ref-addon", spec.BinaryPath)
			require.Equal(t, "1.4.0", spec.Version)
			require.Equal(t, tc.want, spec.Capabilities)

			cached, _ := pl.lastGoodAddonSpec("ref-addon")
			require.Equal(t, []string{coreaddon.CapabilityRecordRelayV1, coreaddon.CapabilityOtlpRelayV1}, cached.Capabilities)
		})
	}
}
