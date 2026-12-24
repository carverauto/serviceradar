package agentgateway

import (
	"context"
	"io"
	"testing"

	"github.com/stretchr/testify/require"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"github.com/carverauto/serviceradar/proto"
)

func TestControlStreamEndedClosesOnlyAnUnusableConnection(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name          string
		err           error
		wantConnected bool
	}{
		{name: "gateway ended the stream", err: io.EOF, wantConnected: true},
		{name: "stream limit", err: status.Error(codes.ResourceExhausted, "Request body too large"), wantConnected: true},
		{name: "unknown agent", err: status.Error(codes.NotFound, "agent not found"), wantConnected: true},
		{name: "protocol refusal", err: status.Error(codes.FailedPrecondition, "hello required"), wantConnected: true},
		{name: "gateway draining", err: status.Error(codes.Unavailable, "received prior goaway: code: NO_ERROR"), wantConnected: false},
		{name: "transport lost", err: io.ErrUnexpectedEOF, wantConnected: false},
		// A connection presents the certificate it was opened with, so a renewed one needs a new connection.
		{name: "certificate revoked", err: status.Error(codes.PermissionDenied, "certificate_revoked"), wantConnected: false},
		{name: "certificate rejected", err: status.Error(codes.Unauthenticated, "invalid client certificate"), wantConnected: false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()

			client := connectedClientForCameraRelayServer(t, nil)

			require.Equal(t, !tt.wantConnected, client.ControlStreamEnded(tt.err))
			require.Equal(t, tt.wantConnected, client.IsConnected())
		})
	}
}

// A config poll and a desktop session share the connection with camera relays, so
// their own failures must not close it.
func TestCallFailuresKeepTheSharedConnection(t *testing.T) {
	t.Parallel()

	calls := map[string]func(context.Context, *GatewayClient) error{
		"config poll": func(ctx context.Context, client *GatewayClient) error {
			_, err := client.GetConfig(ctx, &proto.AgentConfigRequest{AgentId: "agent-1"})
			return err
		},
		"desktop open": func(ctx context.Context, client *GatewayClient) error {
			_, err := client.OpenDesktopMediaSession(ctx, &proto.OpenDesktopMediaSessionRequest{})
			return err
		},
		"desktop heartbeat": func(ctx context.Context, client *GatewayClient) error {
			_, err := client.HeartbeatDesktopMediaSession(ctx, &proto.DesktopMediaHeartbeat{})
			return err
		},
		"desktop close": func(ctx context.Context, client *GatewayClient) error {
			_, err := client.CloseDesktopMediaSession(ctx, &proto.CloseDesktopMediaSessionRequest{})
			return err
		},
	}

	for name, call := range calls {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			client := connectedClientForCameraRelayServer(t, nil)
			client.client = proto.NewAgentGatewayServiceClient(client.conn)

			// The test gateway implements neither service.
			require.Equal(t, codes.Unimplemented, status.Code(call(t.Context(), client)))
			require.True(t, client.IsConnected())
		})
	}
}
