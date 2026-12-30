// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package agent

import (
	"context"
	"testing"

	"github.com/carverauto/serviceradar/go/pkg/edge/sender"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	"github.com/stretchr/testify/require"
)

// Copied records are deliverable as soon as the coordinator can obtain their
// copy authority. Their delivery must not wait for the control records, whose
// acceptance seals the coverage. Until then, the hold protects the local
// evidence even after the gateway has accepted the copied record.
func TestCopiedRecordsReachTheGatewayBeforeCoverageSeals(t *testing.T) {
	store, coordinator, gateway, _, _ := recoveryGapFixture(t, 1)
	defer func() { require.NoError(t, store.Close()) }()
	driveRecoveryTo(t, coordinator, "publish")
	run := coordinator.operation()
	progress, err := run.op.PublicationProgress()
	require.NoError(t, err)
	require.False(t, progress.CoverageSealed)

	destination := run.handles.Destination
	require.Equal(t, uint64(2), destination.NextSequence(), "the readable record was not copied")
	delivery, err := coordinator.Delivery(destination)
	require.NoError(t, err)
	require.True(t, delivery.RequiresCopyGrant())
	stream := &recoveryIngestFixture{}
	id := destination.Identity()
	runner, err := sender.New(destination, stream, sender.Config{
		SpoolID: id.SpoolID, RouteProfile: id.Lane.RouteProfile, TrafficClass: id.Lane.TrafficClass,
		RequestedByteCredits: 1 << 20, RequestedFrameCredits: 16, PersistAcknowledgements: true,
		Grants: delivery, RequireDeliveryGrant: true, BeforeResolve: delivery.BeforeResolve,
	})
	require.NoError(t, err)

	result, runErr := runner.RunOnce(context.Background())
	require.NoError(t, result.GrantRenewal)
	require.Len(t, gateway.copyRequests, 1)
	require.Lenf(t, stream.frames, 1, "the copied record did not reach the stream while coverage is unsealed; the sender pass ended with: %v", runErr)
	require.Equal(t, uint64(1), stream.frames[0].Sequence)
	require.Equal(t, gateway.copyRequests[0].Records[0].RecordBytes, stream.frames[0].RecordBytes)
	require.NotNil(t, stream.frames[0].DeliveryCapability.GetDelivery().GetRollover())
	require.ErrorIs(t, runErr, spool.ErrRecoveryHeld)
	require.Zero(t, destination.Resolved())
}
