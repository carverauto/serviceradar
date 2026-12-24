package agent

import (
	"context"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/peer"
	"google.golang.org/grpc/status"

	"github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/proto"
)

// endingControlStreamServer ends each control stream after its hello with the next
// scripted error, and holds a camera upload until it is released.
type endingControlStreamServer struct {
	proto.UnimplementedAgentGatewayServiceServer
	proto.UnimplementedCameraMediaServiceServer
	ends          chan error
	connections   chan string
	uploadEntered chan struct{}
	releaseUpload chan struct{}
}

func (s *endingControlStreamServer) ControlStream(
	stream grpc.BidiStreamingServer[proto.ControlStreamRequest, proto.ControlStreamResponse],
) error {
	if _, err := stream.Recv(); err != nil {
		return err
	}

	client, _ := peer.FromContext(stream.Context())
	s.connections <- client.Addr.String()

	return <-s.ends
}

func (s *endingControlStreamServer) UploadMedia(
	stream grpc.ClientStreamingServer[proto.MediaChunk, proto.UploadMediaResponse],
) error {
	for {
		if _, err := stream.Recv(); errors.Is(err, io.EOF) {
			break
		} else if err != nil {
			return err
		}
	}

	close(s.uploadEntered)

	select {
	case <-s.releaseUpload:
		return stream.SendAndClose(&proto.UploadMediaResponse{Received: true})
	case <-stream.Context().Done():
		return stream.Context().Err()
	}
}

// Every camera relay shares the agent's gateway connection with the control stream,
// so a stream the gateway ends must be replaced without touching an upload in flight.
func TestControlStreamReopensWithoutInterruptingCameraUploads(t *testing.T) {
	t.Setenv("SR_ALLOW_INSECURE", "true")

	service := &endingControlStreamServer{
		ends:          make(chan error, 3),
		connections:   make(chan string, 3),
		uploadEntered: make(chan struct{}),
		releaseUpload: make(chan struct{}),
	}
	service.ends <- status.Error(codes.ResourceExhausted, "Request body too large")
	service.ends <- nil // the gateway ended the stream cleanly
	service.ends <- status.Error(codes.Internal, "synthetic failure")

	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	require.NoError(t, err)

	server := grpc.NewServer()
	proto.RegisterAgentGatewayServiceServer(server, service)
	proto.RegisterCameraMediaServiceServer(server, service)

	go func() { _ = server.Serve(listener) }()

	t.Cleanup(server.Stop)

	gateway := agentgateway.NewGatewayClient(listener.Addr().String(), nil, createTestLogger())
	t.Cleanup(func() { _ = gateway.Disconnect() })

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	require.NoError(t, gateway.Connect(ctx))

	loop := newTestPushLoop(t, &Server{config: &ServerConfig{AgentID: "agent-synthetic-1"}}, gateway, time.Minute, createTestLogger())

	uploaded := make(chan error, 1)

	go func() {
		_, uploadErr := gateway.UploadMedia(ctx, []*proto.MediaChunk{{RelaySessionId: "relay-synthetic-1", Payload: []byte("frame")}})
		uploaded <- uploadErr
	}()

	select {
	case <-service.uploadEntered:
	case <-ctx.Done():
		t.Fatal("camera upload never reached the gateway")
	}

	for range 3 {
		loop.runControlStream(ctx)
		require.True(t, gateway.IsConnected(), "control stream end closed the gateway connection")
	}

	close(service.releaseUpload)
	require.NoError(t, <-uploaded, "camera upload in flight")

	first := <-service.connections
	assert.Equal(t, first, <-service.connections)
	assert.Equal(t, first, <-service.connections)
}

func TestControlStreamBackoff(t *testing.T) {
	var backoff controlStreamBackoff

	refused := time.Second
	delays := make([]time.Duration, 0, 6)

	for range 6 {
		delays = append(delays, backoff.after(refused))
	}

	assert.Equal(t, []time.Duration{
		5 * time.Second, 10 * time.Second, 20 * time.Second, 40 * time.Second, time.Minute, time.Minute,
	}, delays)

	assert.Equal(t, 5*time.Second, backoff.after(3*time.Hour), "a stream that was accepted starts over")
	assert.Equal(t, 10*time.Second, backoff.after(refused))
}

var errTestHelloMarshal = errors.New("synthetic marshal failure")

type endedControlStream struct {
	err error
}

func (s endedControlStream) Recv() (*proto.ControlStreamResponse, error) { return nil, s.err }

// A gateway that refuses the client certificate can end the stream before its
// hello is sent; the refusal must still reach ControlStreamEnded.
func TestHelloRefusalReadsTheStatusOfAnEndedStream(t *testing.T) {
	refused := status.Error(codes.Unauthenticated, "client certificate revoked")
	stream := endedControlStream{err: refused}

	assert.Equal(t, codes.Unauthenticated, status.Code(helloRefusal(stream, io.EOF)))

	assert.Equal(t, errTestHelloMarshal, helloRefusal(stream, errTestHelloMarshal))
}
