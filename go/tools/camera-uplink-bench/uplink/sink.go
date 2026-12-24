//go:build uplink_prototype

package uplink

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/status"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
	"github.com/carverauto/serviceradar/proto"
	camerapb "github.com/carverauto/serviceradar/proto/camera/prototype/v1"
)

const (
	// The gateway's own HTTP/2 windows and message limit.
	sinkStreamWindow     = 1 << 20
	sinkConnectionWindow = 4 << 20
	sinkMessageLimit     = 16 << 20
	sinkLease            = 30 * time.Second
	sinkAckInterval      = time.Second
)

var errBadRoot = errors.New("root certificate is not PEM")

type sink struct {
	camerapb.UnimplementedCameraMediaPrototypeServiceServer
	meter *meter.Meter
}

// Sink serves StreamMedia over mTLS and only counts what arrives, to prove the
// generator and the network without the product in between.
func Sink(ctx context.Context, address, certDir string, m *meter.Meter, ready func()) error {
	transport, err := sinkCredentials(certDir)
	if err != nil {
		return err
	}
	listener, err := (&net.ListenConfig{}).Listen(ctx, "tcp", address)
	if err != nil {
		return err
	}
	server := grpc.NewServer(
		grpc.Creds(transport),
		grpc.InitialWindowSize(sinkStreamWindow),
		grpc.InitialConnWindowSize(sinkConnectionWindow),
		grpc.MaxRecvMsgSize(sinkMessageLimit),
	)
	camerapb.RegisterCameraMediaPrototypeServiceServer(server, &sink{meter: m})
	stop := context.AfterFunc(ctx, server.Stop)
	defer stop()
	ready()
	return server.Serve(listener)
}

func sinkCredentials(certDir string) (credentials.TransportCredentials, error) {
	certificate, err := tls.LoadX509KeyPair(filepath.Join(certDir, "gateway.pem"), filepath.Join(certDir, "gateway-key.pem"))
	if err != nil {
		return nil, err
	}
	root, err := os.ReadFile(filepath.Join(certDir, "root.pem"))
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(root) {
		return nil, errBadRoot
	}
	return credentials.NewTLS(&tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{certificate},
		ClientAuth:   tls.RequireAndVerifyClientCert,
		ClientCAs:    roots,
	}), nil
}

// StreamMedia implements the prototype service.
func (s *sink) StreamMedia(stream grpc.BidiStreamingServer[camerapb.MediaClientMessage, camerapb.MediaServerMessage]) error {
	first, err := stream.Recv()
	if err != nil {
		return err
	}
	open := first.GetOpen()
	if open == nil {
		return status.Error(codes.InvalidArgument, "the first message must be open")
	}
	err = stream.Send(&camerapb.MediaServerMessage{Message: &camerapb.MediaServerMessage_Opened{
		Opened: &proto.OpenRelaySessionResponse{
			Accepted:           true,
			MediaIngestId:      "sink-" + open.GetRelaySessionId(),
			LeaseExpiresAtUnix: time.Now().Add(sinkLease).Unix(),
		},
	}})
	if err != nil {
		return err
	}
	return s.receive(stream, synth.Blocked(open.GetRelaySessionId()))
}

func (s *sink) receive(stream grpc.BidiStreamingServer[camerapb.MediaClientMessage, camerapb.MediaServerMessage], blocked bool) error {
	acked := time.Now()
	for {
		message, err := stream.Recv()
		if errors.Is(err, io.EOF) || message.GetClose() != nil {
			return nil
		}
		if err != nil {
			return err
		}
		chunk := message.GetChunk()
		tag, err := synth.ParseTag(chunk.GetPayload())
		if err != nil {
			return status.Error(codes.InvalidArgument, err.Error())
		}
		now := time.Now()
		s.meter.Record(tag, len(chunk.GetPayload()), blocked, now)
		if now.Sub(acked) < sinkAckInterval {
			continue
		}
		acked = now
		err = stream.Send(&camerapb.MediaServerMessage{Message: &camerapb.MediaServerMessage_Ack{
			Ack: &camerapb.MediaAck{LastSequence: chunk.GetSequence(), LeaseExpiresAtUnix: now.Add(sinkLease).Unix()},
		}})
		if err != nil {
			return err
		}
	}
}
