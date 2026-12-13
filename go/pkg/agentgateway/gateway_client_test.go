package agentgateway

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"go.uber.org/mock/gomock"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	goproto "google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

func TestGetConfigTreatsSameVersionResponseAsNotModified(t *testing.T) {
	ctrl := gomock.NewController(t)
	defer ctrl.Finish()

	mockClient := proto.NewMockAgentGatewayServiceClient(ctrl)
	client := NewGatewayClient("gateway:50052", nil, logger.NewTestLogger())
	client.client = mockClient
	client.connected = true

	req := &proto.AgentConfigRequest{
		AgentId:       "agent-1",
		ConfigVersion: "vabc123",
	}

	mockClient.EXPECT().
		StreamConfig(gomock.Any(), req).
		Return(nil, status.Error(codes.Unimplemented, "stream config not available"))

	mockClient.EXPECT().
		GetConfig(gomock.Any(), req).
		Return(&proto.AgentConfigResponse{
			NotModified:   false,
			ConfigVersion: "vabc123",
		}, nil)

	resp, err := client.GetConfig(context.Background(), req)
	if err != nil {
		t.Fatalf("GetConfig returned error: %v", err)
	}
	if !resp.NotModified {
		t.Fatal("expected same-version response to be marked not modified")
	}
}

func TestGetConfigUsesStreamedConfig(t *testing.T) {
	ctrl := gomock.NewController(t)
	defer ctrl.Finish()

	mockClient := proto.NewMockAgentGatewayServiceClient(ctrl)
	client := NewGatewayClient("gateway:50052", nil, logger.NewTestLogger())
	client.client = mockClient
	client.connected = true

	req := &proto.AgentConfigRequest{
		AgentId:       "agent-1",
		ConfigVersion: "vold",
	}
	resp := &proto.AgentConfigResponse{
		ConfigVersion:         "vnew",
		ConfigTimestamp:       1_779_225_600,
		HeartbeatIntervalSec:  30,
		ConfigPollIntervalSec: 60,
		ConfigJson:            []byte(`{"sweep":{"groups":[{"device_targets":[{"network":"10.46.0.10/32"}]}]}}`),
	}

	mockClient.EXPECT().
		StreamConfig(gomock.Any(), req).
		Return(&configChunkStream{chunks: configResponseChunksForTest(t, resp, 32)}, nil)

	got, err := client.GetConfig(context.Background(), req)
	if err != nil {
		t.Fatalf("GetConfig returned error: %v", err)
	}
	if !goproto.Equal(got, resp) {
		t.Fatal("streamed config response did not match original response")
	}
}

func TestReassembleConfigChunksAcceptsLargeDeviceTargetConfig(t *testing.T) {
	t.Parallel()

	deviceTargetJSON := `{"network":"10.46.0.10/32","query_label":"prod","source":"srql","metadata":{"sweep_group_id":"group-1","target_query":"devices where site = 'demo'","device_uid":"dev-1","hostname":"edge-1","discovery_sources":"srql"}}`
	configJSON := `{"sweep":{"groups":[{"name":"srql-production","interval":"5m","device_targets":[` +
		strings.TrimSuffix(strings.Repeat(deviceTargetJSON+",", 25000), ",") +
		`]}}]}}`
	resp := &proto.AgentConfigResponse{
		ConfigVersion:         "vlarge",
		ConfigTimestamp:       1_779_225_600,
		HeartbeatIntervalSec:  30,
		ConfigPollIntervalSec: 60,
		ConfigJson:            []byte(configJSON),
	}

	chunks := configResponseChunksForTest(t, resp, 1024*1024)

	got, err := ReassembleConfigChunks(chunks)
	if err != nil {
		t.Fatalf("ReassembleConfigChunks returned error: %v", err)
	}
	if !goproto.Equal(got, resp) {
		t.Fatal("reassembled config response did not match original response")
	}
	if len(chunks) < 2 {
		t.Fatalf("expected multi-chunk response, got %d chunk(s)", len(chunks))
	}
}

func TestReassembleConfigChunksRejectsChecksumMismatch(t *testing.T) {
	t.Parallel()

	resp := &proto.AgentConfigResponse{
		ConfigVersion:   "v1",
		ConfigTimestamp: 1,
		ConfigJson:      []byte(`{"checks":[]}`),
	}
	chunks := configResponseChunksForTest(t, resp, 1024)
	chunks[0].PayloadSha256 = strings.Repeat("0", 64)

	_, err := ReassembleConfigChunks(chunks)
	if !errors.Is(err, ErrInvalidConfigStream) {
		t.Fatalf("ReassembleConfigChunks error = %v, want %v", err, ErrInvalidConfigStream)
	}
}

func TestReassembleConfigChunksRejectsMetadataMismatch(t *testing.T) {
	t.Parallel()

	resp := &proto.AgentConfigResponse{
		ConfigVersion:   "v1",
		ConfigTimestamp: 1,
		ConfigJson:      []byte(`{"checks":[]}`),
	}
	chunks := configResponseChunksForTest(t, resp, 1024)
	chunks[0].ConfigVersion = "v2"

	_, err := ReassembleConfigChunks(chunks)
	if !errors.Is(err, ErrInvalidConfigStream) {
		t.Fatalf("ReassembleConfigChunks error = %v, want %v", err, ErrInvalidConfigStream)
	}
}

func TestReassembleConfigChunksRejectsOutOfOrderChunks(t *testing.T) {
	t.Parallel()

	resp := &proto.AgentConfigResponse{
		ConfigVersion:   "v1",
		ConfigTimestamp: 1,
		ConfigJson:      []byte(strings.Repeat("x", 4096)),
	}
	chunks := configResponseChunksForTest(t, resp, 1024)
	chunks[0], chunks[1] = chunks[1], chunks[0]

	_, err := ReassembleConfigChunks(chunks)
	if !errors.Is(err, ErrInvalidConfigStream) {
		t.Fatalf("ReassembleConfigChunks error = %v, want %v", err, ErrInvalidConfigStream)
	}
}

func TestDesktopMediaMethodsFailWhenDisconnected(t *testing.T) {
	t.Parallel()

	client := NewGatewayClient("gateway:50052", nil, logger.NewTestLogger())
	ctx := context.Background()

	if _, err := client.OpenDesktopMediaSession(ctx, &proto.OpenDesktopMediaSessionRequest{}); !errors.Is(err, ErrGatewayNotConnected) {
		t.Fatalf("OpenDesktopMediaSession error = %v, want %v", err, ErrGatewayNotConnected)
	}

	if _, err := client.StreamDesktopMedia(ctx); !errors.Is(err, ErrGatewayNotConnected) {
		t.Fatalf("StreamDesktopMedia error = %v, want %v", err, ErrGatewayNotConnected)
	}

	if _, err := client.HeartbeatDesktopMediaSession(ctx, &proto.DesktopMediaHeartbeat{}); !errors.Is(err, ErrGatewayNotConnected) {
		t.Fatalf("HeartbeatDesktopMediaSession error = %v, want %v", err, ErrGatewayNotConnected)
	}

	if _, err := client.CloseDesktopMediaSession(ctx, &proto.CloseDesktopMediaSessionRequest{}); !errors.Is(err, ErrGatewayNotConnected) {
		t.Fatalf("CloseDesktopMediaSession error = %v, want %v", err, ErrGatewayNotConnected)
	}
}

func configResponseChunksForTest(t *testing.T, resp *proto.AgentConfigResponse, chunkSize int) []*proto.AgentConfigChunk {
	t.Helper()

	payload, err := goproto.Marshal(resp)
	if err != nil {
		t.Fatalf("marshal config response: %v", err)
	}

	sum := sha256.Sum256(payload)
	checksum := hex.EncodeToString(sum[:])
	totalChunks := (len(payload) + chunkSize - 1) / chunkSize
	if totalChunks == 0 {
		totalChunks = 1
	}

	chunks := make([]*proto.AgentConfigChunk, 0, totalChunks)
	for i := 0; i < totalChunks; i++ {
		offset := i * chunkSize
		end := offset + chunkSize
		if end > len(payload) {
			end = len(payload)
		}

		chunks = append(chunks, &proto.AgentConfigChunk{
			AgentId:         "agent-1",
			ConfigVersion:   resp.ConfigVersion,
			ConfigTimestamp: resp.ConfigTimestamp,
			NotModified:     resp.NotModified,
			Payload:         payload[offset:end],
			IsFinal:         i == totalChunks-1,
			ChunkIndex:      int32(i),
			TotalChunks:     int32(totalChunks),
			PayloadSha256:   checksum,
		})
	}

	return chunks
}

type configChunkStream struct {
	grpc.ClientStream
	chunks []*proto.AgentConfigChunk
	index  int
}

func (s *configChunkStream) Recv() (*proto.AgentConfigChunk, error) {
	if s.index >= len(s.chunks) {
		return nil, io.EOF
	}

	chunk := s.chunks[s.index]
	s.index++

	return chunk, nil
}

// A caller that cancels its Hello (an enrollment whose owner shut down) must not
// tear down the shared connection and its security provider; a transport
// failure still must.
func TestHelloDropsConnectionOnlyOnTransportFailure(t *testing.T) {
	tests := []struct {
		name          string
		callerCancels bool
		rpcErr        error
		wantConnected bool
	}{
		{name: "caller cancelled", callerCancels: true, wantConnected: true},
		{name: "transport unavailable", rpcErr: status.Error(codes.Unavailable, "connection lost"), wantConnected: false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ctrl := gomock.NewController(t)
			mockClient := proto.NewMockAgentGatewayServiceClient(ctrl)
			client := NewGatewayClient("gateway:50052", nil, logger.NewTestLogger())
			client.client = mockClient
			client.connected = true

			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			if tt.callerCancels {
				cancel()
			}

			mockClient.EXPECT().
				Hello(gomock.Any(), gomock.Any()).
				DoAndReturn(func(rpcCtx context.Context, _ *proto.AgentHelloRequest, _ ...grpc.CallOption) (*proto.AgentHelloResponse, error) {
					if tt.rpcErr != nil {
						return nil, tt.rpcErr
					}
					return nil, status.FromContextError(rpcCtx.Err()).Err()
				})

			_, err := client.Hello(ctx, &proto.AgentHelloRequest{AgentId: "agent-1"})
			if err == nil {
				t.Fatal("Hello returned nil error")
			}
			if connected := client.connected && client.client != nil; connected != tt.wantConnected {
				t.Fatalf("connected after Hello error = %v, want %v", connected, tt.wantConnected)
			}
		})
	}
}

// A slow PushStatus that times out or is cancelled must not tear down the
// shared gateway connection used by concurrent heartbeats and ControlStream;
// transport loss (Unavailable) still must.
func TestPushStatusDropsConnectionOnlyOnTransportFailure(t *testing.T) {
	tests := []struct {
		name          string
		rpcErr        error
		wantConnected bool
	}{
		{name: "deadline exceeded", rpcErr: status.Error(codes.DeadlineExceeded, "slow push"), wantConnected: true},
		{name: "context canceled", rpcErr: context.Canceled, wantConnected: true},
		{name: "transport unavailable", rpcErr: status.Error(codes.Unavailable, "connection lost"), wantConnected: false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ctrl := gomock.NewController(t)
			mockClient := proto.NewMockAgentGatewayServiceClient(ctrl)
			client := NewGatewayClient("gateway:50052", nil, logger.NewTestLogger())
			client.client = mockClient
			client.connected = true

			mockClient.EXPECT().
				PushStatus(gomock.Any(), gomock.Any()).
				Return(nil, tt.rpcErr)

			_, err := client.PushStatus(t.Context(), &proto.GatewayStatusRequest{AgentId: "agent-1"})
			if err == nil {
				t.Fatal("PushStatus returned nil error")
			}
			if connected := client.connected && client.client != nil; connected != tt.wantConnected {
				t.Fatalf("connected after PushStatus error = %v, want %v", connected, tt.wantConnected)
			}
		})
	}
}

type sharedConnGatewayServer struct {
	proto.UnimplementedAgentGatewayServiceServer

	slowStarted chan struct{}
}

func (s *sharedConnGatewayServer) PushStatus(
	ctx context.Context,
	req *proto.GatewayStatusRequest,
) (*proto.GatewayStatusResponse, error) {
	if len(req.GetServices()) == 0 {
		return &proto.GatewayStatusResponse{Received: true}, nil
	}

	if req.GetServices()[0].GetServiceName() == "slow-cancel" {
		select {
		case s.slowStarted <- struct{}{}:
		default:
		}
	}

	<-ctx.Done()
	return nil, status.FromContextError(ctx.Err()).Err()
}

func (s *sharedConnGatewayServer) ControlStream(
	stream grpc.BidiStreamingServer[proto.ControlStreamRequest, proto.ControlStreamResponse],
) error {
	for {
		req, err := stream.Recv()
		if err != nil {
			return err
		}
		cmdID := "ctrl-ok"
		if hello := req.GetHello(); hello != nil && hello.GetAgentId() != "" {
			cmdID = "ack-" + hello.GetAgentId()
		}
		if err := stream.Send(&proto.ControlStreamResponse{
			Payload: &proto.ControlStreamResponse_Command{
				Command: &proto.CommandRequest{CommandId: cmdID},
			},
		}); err != nil {
			return err
		}
	}
}

// Exercises a real in-process gRPC connection to verify that call-scoped
// DeadlineExceeded and context cancellation on a slow PushStatus keep the
// shared connection, concurrent ControlStream, and liveness heartbeats alive,
// while transport loss (Unavailable) tears the connection down.
func TestPushStatusRealGRPCSharedConnectionSurvival(t *testing.T) {
	t.Setenv("SR_ALLOW_INSECURE", "true")

	gw := &sharedConnGatewayServer{
		slowStarted: make(chan struct{}, 4),
	}
	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	grpcServer := grpc.NewServer()
	proto.RegisterAgentGatewayServiceServer(grpcServer, gw)
	go func() { _ = grpcServer.Serve(lis) }()
	t.Cleanup(func() {
		grpcServer.Stop()
		_ = lis.Close()
	})

	client := NewGatewayClient(lis.Addr().String(), nil, logger.NewTestLogger())
	t.Cleanup(func() { _ = client.Disconnect() })

	if err := client.Connect(t.Context()); err != nil {
		t.Fatalf("Connect: %v", err)
	}

	ctrlCtx, ctrlCancel := context.WithCancel(t.Context())
	defer ctrlCancel()
	ctrlStream, err := client.ControlStream(ctrlCtx)
	if err != nil {
		t.Fatalf("ControlStream: %v", err)
	}

	assertControlAndHeartbeatHealthy := func(label string) {
		t.Helper()
		if !client.IsConnected() {
			t.Fatalf("%s: expected GatewayClient to remain connected", label)
		}

		hbResp, hbErr := client.PushStatus(t.Context(), &proto.GatewayStatusRequest{AgentId: "agent-1"})
		if hbErr != nil || !hbResp.GetReceived() {
			t.Fatalf("%s: concurrent empty-service heartbeat PushStatus = (%v, %v), want received=true", label, hbResp, hbErr)
		}

		if err := ctrlStream.Send(&proto.ControlStreamRequest{
			Payload: &proto.ControlStreamRequest_Hello{
				Hello: &proto.ControlStreamHello{AgentId: "agent-1"},
			},
		}); err != nil {
			t.Fatalf("%s: ControlStream.Send failed: %v", label, err)
		}
		ctrlResp, err := ctrlStream.Recv()
		if err != nil {
			t.Fatalf("%s: ControlStream.Recv failed: %v", label, err)
		}
		if got := ctrlResp.GetCommand().GetCommandId(); got != "ack-agent-1" {
			t.Fatalf("%s: ControlStream command_id = %q, want ack-agent-1", label, got)
		}
	}

	assertControlAndHeartbeatHealthy("initial")

	slowReq := &proto.GatewayStatusRequest{
		AgentId: "agent-1",
		Services: []*proto.GatewayServiceStatus{
			{ServiceName: "slow-svc", Available: true},
		},
	}

	// 1. Slow PushStatus hitting DeadlineExceeded must not drop the shared connection.
	dlCtx, dlCancel := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer dlCancel()
	_, err = client.PushStatus(dlCtx, slowReq)
	if status.Code(err) != codes.DeadlineExceeded {
		t.Fatalf("slow PushStatus deadline error = %v (code %v), want DeadlineExceeded", err, status.Code(err))
	}
	assertControlAndHeartbeatHealthy("after deadline exceeded")

	// 2. Slow PushStatus cancelled by caller must not drop the shared connection.
	cancelReq := &proto.GatewayStatusRequest{
		AgentId: "agent-1",
		Services: []*proto.GatewayServiceStatus{
			{ServiceName: "slow-cancel", Available: true},
		},
	}
	cancelCtx, cancelSlow := context.WithCancel(t.Context())
	slowErrCh := make(chan error, 1)
	go func() {
		_, pushErr := client.PushStatus(cancelCtx, cancelReq)
		slowErrCh <- pushErr
	}()
	select {
	case <-gw.slowStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for cancellable PushStatus to reach server")
	}
	cancelSlow()
	select {
	case err = <-slowErrCh:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for cancelled PushStatus to return")
	}
	if status.Code(err) != codes.Canceled && !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled PushStatus error = %v (code %v), want Canceled", err, status.Code(err))
	}
	assertControlAndHeartbeatHealthy("after context canceled")

	// 3. Real transport loss (server stop -> Unavailable) must tear down the connection.
	ctrlCancel()
	grpcServer.Stop()
	_ = lis.Close()

	_, err = client.PushStatus(t.Context(), &proto.GatewayStatusRequest{AgentId: "agent-1"})
	if status.Code(err) != codes.Unavailable {
		t.Fatalf("PushStatus after server stop error = %v (code %v), want Unavailable", err, status.Code(err))
	}
	if client.IsConnected() {
		t.Fatal("expected GatewayClient to disconnect after transport Unavailable failure")
	}
}
