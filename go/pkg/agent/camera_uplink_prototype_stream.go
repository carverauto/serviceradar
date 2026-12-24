//go:build uplink_prototype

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
	"context"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"

	"google.golang.org/grpc"

	"github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/proto"
	camerapb "github.com/carverauto/serviceradar/proto/camera/prototype/v1"
)

var (
	errMediaPoolFull      = errors.New("every media connection carries its full number of streams")
	errMediaStreamUnknown = errors.New("no media stream for the relay session")
	errMediaStreamAnswer  = errors.New("gateway did not answer the open message with opened")
)

// mediaStreamPool lets the relay manager send over StreamMedia: one stream per
// camera, spread over connections that carry nothing else.
type mediaStreamPool struct {
	clients              []*agentgateway.GatewayClient
	streamsPerConnection int

	mu      sync.Mutex
	opened  int
	streams map[string]*mediaStream
}

type mediaStream struct {
	stream grpc.BidiStreamingClient[camerapb.MediaClientMessage, camerapb.MediaServerMessage]
	cancel context.CancelFunc
	ack    atomic.Pointer[camerapb.MediaAck]
	// done closes when the gateway ended the stream; err is set before that.
	done chan struct{}
	err  error
}

func newMediaStreamPool(clients []*agentgateway.GatewayClient, streamsPerConnection int) *mediaStreamPool {
	return &mediaStreamPool{
		clients:              clients,
		streamsPerConnection: streamsPerConnection,
		streams:              make(map[string]*mediaStream),
	}
}

func (p *mediaStreamPool) GetGatewayID() string { return p.clients[0].GetGatewayID() }

func (p *mediaStreamPool) OpenRelaySession(ctx context.Context, request *proto.OpenRelaySessionRequest) (*proto.OpenRelaySessionResponse, error) {
	client, err := p.nextClient()
	if err != nil {
		return nil, err
	}

	streamCtx, cancel := context.WithCancel(ctx)
	stream, err := client.StreamMedia(streamCtx)
	if err != nil {
		cancel()
		return nil, err
	}
	opened, err := openMediaStream(stream, request)
	if err != nil {
		cancel()
		return nil, err
	}

	media := &mediaStream{stream: stream, cancel: cancel, done: make(chan struct{})}
	media.ack.Store(&camerapb.MediaAck{LeaseExpiresAtUnix: opened.GetLeaseExpiresAtUnix()})
	go media.receive()

	p.mu.Lock()
	p.streams[request.GetRelaySessionId()] = media
	p.mu.Unlock()
	return opened, nil
}

func openMediaStream(
	stream grpc.BidiStreamingClient[camerapb.MediaClientMessage, camerapb.MediaServerMessage],
	request *proto.OpenRelaySessionRequest,
) (*proto.OpenRelaySessionResponse, error) {
	err := stream.Send(&camerapb.MediaClientMessage{Message: &camerapb.MediaClientMessage_Open{Open: request}})
	if err != nil {
		return nil, fmt.Errorf("send open: %w", err)
	}
	answer, err := stream.Recv()
	if err != nil {
		return nil, fmt.Errorf("receive opened: %w", err)
	}
	if answer.GetOpened() == nil {
		return nil, errMediaStreamAnswer
	}
	return answer.GetOpened(), nil
}

// nextClient fills one connection before it uses the next, so that a run with
// 32, 64 or 96 streams per connection measures exactly that.
func (p *mediaStreamPool) nextClient() (*agentgateway.GatewayClient, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	index := p.opened / p.streamsPerConnection
	if index >= len(p.clients) {
		return nil, errMediaPoolFull
	}
	p.opened++
	return p.clients[index], nil
}

func (m *mediaStream) receive() {
	defer close(m.done)
	for {
		message, err := m.stream.Recv()
		if err != nil {
			m.err = err
			return
		}
		if ack := message.GetAck(); ack != nil {
			m.ack.Store(ack)
		}
	}
}

func (p *mediaStreamPool) lookup(relaySessionID string) (*mediaStream, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	media := p.streams[relaySessionID]
	if media == nil {
		return nil, errMediaStreamUnknown
	}
	return media, nil
}

// UploadMedia sends the frames and does not wait for core. Send blocks while the
// gateway's HTTP/2 window is full, which is the design's backpressure.
func (p *mediaStreamPool) UploadMedia(_ context.Context, chunks []*proto.MediaChunk) (*proto.UploadMediaResponse, error) {
	media, err := p.lookup(chunks[0].GetRelaySessionId())
	if err != nil {
		return nil, err
	}
	for _, chunk := range chunks {
		// The gateway bound these at open.
		chunk.RelaySessionId, chunk.MediaIngestId, chunk.AgentId = "", "", ""
		if err := media.stream.Send(&camerapb.MediaClientMessage{Message: &camerapb.MediaClientMessage_Chunk{Chunk: chunk}}); err != nil {
			// Send only says that the stream ended. Recv has the gateway's reason.
			<-media.done
			return nil, fmt.Errorf("media stream ended: %w", media.err)
		}
	}
	return &proto.UploadMediaResponse{Received: true, LastSequence: media.ack.Load().GetLastSequence()}, nil
}

// HeartbeatRelaySession answers from the last acknowledgement, which renewed the lease.
func (p *mediaStreamPool) HeartbeatRelaySession(_ context.Context, heartbeat *proto.RelayHeartbeat) (*proto.RelayHeartbeatAck, error) {
	media, err := p.lookup(heartbeat.GetRelaySessionId())
	if err != nil {
		return nil, err
	}
	return &proto.RelayHeartbeatAck{Accepted: true, LeaseExpiresAtUnix: media.ack.Load().GetLeaseExpiresAtUnix()}, nil
}

func (p *mediaStreamPool) CloseRelaySession(ctx context.Context, request *proto.CloseRelaySessionRequest) (*proto.CloseRelaySessionResponse, error) {
	media, err := p.lookup(request.GetRelaySessionId())
	if err != nil {
		return nil, err
	}
	p.mu.Lock()
	delete(p.streams, request.GetRelaySessionId())
	p.mu.Unlock()
	defer media.cancel()

	err = media.stream.Send(&camerapb.MediaClientMessage{
		Message: &camerapb.MediaClientMessage_Close{Close: &camerapb.MediaClose{Reason: request.GetReason()}},
	})
	if err != nil {
		return nil, fmt.Errorf("send close: %w", err)
	}
	if err := media.stream.CloseSend(); err != nil {
		return nil, fmt.Errorf("close media stream: %w", err)
	}
	select {
	case <-media.done:
		return &proto.CloseRelaySessionResponse{Closed: true}, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
