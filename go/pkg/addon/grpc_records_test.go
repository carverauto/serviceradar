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

package addon

import (
	"bytes"
	"context"
	"io"
	"testing"
	"testing/synctest"
	"time"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
)

// referenceDataAddon is a generic add-on that advertises all three data
// capabilities. It hands every inbound digest frame and return to the test, acks
// each one, and relays the records it was given until they are acked.
type referenceDataAddon struct {
	baseAddon
	records  []*addonpb.AddonRecordFrame
	digests  chan *addonpb.MediaDigestFrame
	returns  chan *addonpb.RecordReturnFrame
	relayAck chan uint64
}

func newReferenceDataAddon(records ...*addonpb.AddonRecordFrame) *referenceDataAddon {
	return &referenceDataAddon{
		records:  records,
		digests:  make(chan *addonpb.MediaDigestFrame, 8),
		returns:  make(chan *addonpb.RecordReturnFrame, 8),
		relayAck: make(chan uint64, 8),
	}
}

// consumeAndAck hands each inbound message to seen and then acks it with ackOf.
func consumeAndAck[F any, A any](ctx context.Context, in <-chan F, seen chan<- F, ackOf func(F) A) <-chan A {
	acks := make(chan A)
	go func() {
		defer close(acks)
		for {
			select {
			case <-ctx.Done():
				return
			case msg, ok := <-in:
				if !ok {
					return
				}
				seen <- msg
				select {
				case acks <- ackOf(msg):
				case <-ctx.Done():
					return
				}
			}
		}
	}()
	return acks
}

func (a *referenceDataAddon) StreamMediaDigests(
	ctx context.Context, frames <-chan *addonpb.MediaDigestFrame,
) (<-chan uint64, error) {
	return consumeAndAck(ctx, frames, a.digests, (*addonpb.MediaDigestFrame).GetFrameId), nil
}

func (a *referenceDataAddon) StreamRecordReturns(
	ctx context.Context, frames <-chan *addonpb.RecordReturnFrame,
) (<-chan string, error) {
	return consumeAndAck(ctx, frames, a.returns, (*addonpb.RecordReturnFrame).GetReturnId), nil
}

func (a *referenceDataAddon) RelayRecords(ctx context.Context, acks <-chan uint64) (<-chan *addonpb.AddonRecordFrame, error) {
	frames := make(chan *addonpb.AddonRecordFrame)
	go func() {
		defer close(frames)
		for _, frame := range a.records {
			select {
			case frames <- frame:
			case <-ctx.Done():
				return
			}
		}
		for {
			select {
			case <-ctx.Done():
				return
			case watermark, ok := <-acks:
				if !ok {
					return
				}
				a.relayAck <- watermark
			}
		}
	}()
	return frames, nil
}

func recvWithin[T any](t *testing.T, ctx context.Context, ch <-chan T, what string) T {
	t.Helper()
	select {
	case v, ok := <-ch:
		if !ok {
			t.Fatalf("%s: channel closed", what)
		}
		return v
	case <-ctx.Done():
		t.Fatalf("timed out waiting for %s", what)
	}
	panic("unreachable")
}

func testContext(t *testing.T) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	return ctx
}

func TestStreamMediaDigestsDeliversEveryEntryKindAndAcks(t *testing.T) {
	impl := newReferenceDataAddon()
	client := dialRelayClient(t, impl)
	ctx := testContext(t)

	frames, acks, err := client.StreamMediaDigests(ctx)
	if err != nil {
		t.Fatalf("StreamMediaDigests: %v", err)
	}

	stream := func(kind addonpb.MediaDigestEntryKind) *addonpb.MediaDigestEntry {
		return &addonpb.MediaDigestEntry{
			Kind:            kind,
			CameraSourceId:  "camera-01",
			StreamProfileId: "main",
			RelaySessionId:  "session-01",
		}
	}
	accessUnit := stream(addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_ACCESS_UNIT)
	accessUnit.Pts = 90000
	accessUnit.Codec = "h264"
	accessUnit.Digest = bytes.Repeat([]byte{0xab}, MediaDigestBytes)
	gap := stream(addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_GAP)
	gap.DroppedCount = 17

	want := []*addonpb.MediaDigestFrame{
		{FrameId: 1, Entries: []*addonpb.MediaDigestEntry{
			stream(addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_START), accessUnit,
		}},
		{FrameId: 2, Entries: []*addonpb.MediaDigestEntry{
			gap, stream(addonpb.MediaDigestEntryKind_MEDIA_DIGEST_ENTRY_KIND_SESSION_STOP),
		}},
	}
	for _, frame := range want {
		frames <- frame
		if got := recvWithin(t, ctx, impl.digests, "digest frame"); !proto.Equal(got, frame) {
			t.Fatalf("add-on received %v, want %v", got, frame)
		}
		if got := recvWithin(t, ctx, acks, "digest ack"); got != frame.GetFrameId() {
			t.Fatalf("ack = %d, want %d", got, frame.GetFrameId())
		}
	}
	close(frames)
}

func TestRelayRecordsCarriesPayloadBytesAndAckWatermarks(t *testing.T) {
	records := []*addonpb.AddonRecordFrame{
		{Seq: 1, Payload: []byte{0x00, 0xff, 0x10}},
		{Seq: 2, Payload: bytes.Repeat([]byte{0x5a}, 262144)},
	}
	impl := newReferenceDataAddon(records...)
	client := dialRelayClient(t, impl)
	ctx := testContext(t)

	frames, acks, err := client.RelayRecords(ctx)
	if err != nil {
		t.Fatalf("RelayRecords: %v", err)
	}
	for _, record := range records {
		if got := recvWithin(t, ctx, frames, "record frame"); !proto.Equal(got, record) {
			t.Fatalf("agent received seq %d with %d bytes, want seq %d with %d bytes",
				got.GetSeq(), len(got.GetPayload()), record.GetSeq(), len(record.GetPayload()))
		}
	}
	acks <- 2
	if got := recvWithin(t, ctx, impl.relayAck, "relay ack"); got != 2 {
		t.Fatalf("add-on saw watermark %d, want 2", got)
	}
	close(acks)
}

func TestRelayRecordsRefusesFramesOutsideTheContract(t *testing.T) {
	cases := map[string][]*addonpb.AddonRecordFrame{
		"zero seq":      {{Seq: 0, Payload: []byte("x")}},
		"empty payload": {{Seq: 1}},
		"oversized":     {{Seq: 1, Payload: make([]byte, 262145)}},
		"seq not increasing": {
			{Seq: 8, Payload: []byte("x")},
			{Seq: 7, Payload: []byte("y")},
		},
	}
	for name, frames := range cases {
		t.Run(name, func(t *testing.T) {
			client := dialRelayClient(t, newReferenceDataAddon(frames...))
			ctx := testContext(t)

			stream, err := client.client.RelayRecords(ctx)
			if err != nil {
				t.Fatalf("RelayRecords: %v", err)
			}
			for _, valid := range frames[:len(frames)-1] {
				got, err := stream.Recv()
				if err != nil || got.GetSeq() != valid.GetSeq() {
					t.Fatalf("Recv = seq %d, %v; want seq %d", got.GetSeq(), err, valid.GetSeq())
				}
			}
			if _, err := stream.Recv(); status.Code(err) != codes.InvalidArgument {
				t.Fatalf("Recv error = %v, want InvalidArgument", err)
			}
		})
	}
}

func TestStreamRecordReturnsDeliversPayloadAndAcksByReturnID(t *testing.T) {
	impl := newReferenceDataAddon()
	client := dialRelayClient(t, impl)
	ctx := testContext(t)

	frames, acks, err := client.StreamRecordReturns(ctx)
	if err != nil {
		t.Fatalf("StreamRecordReturns: %v", err)
	}

	sent := &addonpb.RecordReturnFrame{
		ReturnId: "consumer-msg-7",
		AddonId:  "example-addon",
		Instance: "assignment-01",
		Payload:  []byte{0x01, 0x00, 0xfe},
	}
	// The same return twice: delivery is at least once, so a repeat must reach
	// the add-on and be acked again rather than be swallowed by the transport.
	for range 2 {
		frames <- sent
		if got := recvWithin(t, ctx, impl.returns, "return frame"); !proto.Equal(got, sent) {
			t.Fatalf("add-on received %v, want %v", got, sent)
		}
		if got := recvWithin(t, ctx, acks, "return ack"); got != sent.GetReturnId() {
			t.Fatalf("ack = %q, want %q", got, sent.GetReturnId())
		}
	}
	close(frames)
}

func TestDataCapabilityStreamsAreUnimplementedWithoutCapability(t *testing.T) {
	client := dialRelayClient(t, baseAddon{})
	ctx := testContext(t)

	open := map[string]func() error{
		CapabilityMediaDigestFeedV1: func() error {
			stream, err := client.client.StreamMediaDigests(ctx)
			if err != nil {
				return err
			}
			_, err = stream.Recv()
			return err
		},
		CapabilityRecordRelayV1: func() error {
			stream, err := client.client.RelayRecords(ctx)
			if err != nil {
				return err
			}
			_, err = stream.Recv()
			return err
		},
		CapabilityRecordReturnV1: func() error {
			stream, err := client.client.StreamRecordReturns(ctx)
			if err != nil {
				return err
			}
			_, err = stream.Recv()
			return err
		},
	}
	for capability, call := range open {
		if err := call(); status.Code(err) != codes.Unimplemented {
			t.Fatalf("%s: error = %v, want Unimplemented", capability, err)
		}
	}
}

// departedPeerStream is a client stream whose peer has already sent its last
// messages and gone away: Recv yields those messages and then io.EOF, and every
// Send fails with io.EOF.
type departedPeerStream[Req any, Resp any] struct {
	grpc.ClientStream
	pending []Resp
}

func (s *departedPeerStream[Req, Resp]) Send(Req) error { return io.EOF }

func (s *departedPeerStream[Req, Resp]) Recv() (Resp, error) {
	if len(s.pending) == 0 {
		var zero Resp
		return zero, io.EOF
	}
	msg := s.pending[0]
	s.pending = s.pending[1:]
	return msg, nil
}

func (s *departedPeerStream[Req, Resp]) CloseSend() error { return nil }

// departedPeerClient hands out departedPeerStreams for the data streams.
type departedPeerClient struct {
	addonpb.AddonServiceClient
	digestAck *addonpb.MediaDigestAck
	returnAck *addonpb.RecordReturnAck
	records   []*addonpb.AddonRecordFrame
}

func (c departedPeerClient) StreamMediaDigests(
	context.Context, ...grpc.CallOption,
) (addonpb.AddonService_StreamMediaDigestsClient, error) {
	return &departedPeerStream[*addonpb.MediaDigestFrame, *addonpb.MediaDigestAck]{
		pending: []*addonpb.MediaDigestAck{c.digestAck},
	}, nil
}

func (c departedPeerClient) StreamRecordReturns(
	context.Context, ...grpc.CallOption,
) (addonpb.AddonService_StreamRecordReturnsClient, error) {
	return &departedPeerStream[*addonpb.RecordReturnFrame, *addonpb.RecordReturnAck]{
		pending: []*addonpb.RecordReturnAck{c.returnAck},
	}, nil
}

func (c departedPeerClient) RelayRecords(
	context.Context, ...grpc.CallOption,
) (addonpb.AddonService_RelayRecordsClient, error) {
	return &departedPeerStream[*addonpb.RecordRelayAck, *addonpb.AddonRecordFrame]{pending: c.records}, nil
}

// expectFinalAckAfterSendFails sends one frame that fails, waits until every
// client goroutine has finished handling that failure, and only then reads the
// acks: the pending final ack must still arrive, followed by the close.
func expectFinalAckAfterSendFails[F any, A comparable](
	t *testing.T, frames chan<- F, acks <-chan A, frame F, want A,
) {
	t.Helper()
	frames <- frame
	synctest.Wait()

	got, ok := <-acks
	if !ok || got != want {
		t.Fatalf("first ack = %v (open %v), want %v", got, ok, want)
	}
	if extra, ok := <-acks; ok {
		t.Fatalf("unexpected %v after the final ack", extra)
	}
	synctest.Wait()
}

func TestStreamMediaDigestsDeliversFinalAckAfterSendFails(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &grpcClient{client: departedPeerClient{digestAck: &addonpb.MediaDigestAck{AckedFrameId: 4}}}

		frames, acks, err := client.StreamMediaDigests(t.Context())
		if err != nil {
			t.Fatalf("StreamMediaDigests: %v", err)
		}
		expectFinalAckAfterSendFails(t, frames, acks, &addonpb.MediaDigestFrame{FrameId: 5}, uint64(4))

		select {
		case frames <- &addonpb.MediaDigestFrame{FrameId: 6}:
			t.Fatal("digest frame handed to a stream that has ended")
		default:
		}
	})
}

func TestStreamRecordReturnsDeliversFinalAckAfterSendFails(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &grpcClient{client: departedPeerClient{returnAck: &addonpb.RecordReturnAck{ReturnId: "consumer-msg-9"}}}

		frames, acks, err := client.StreamRecordReturns(t.Context())
		if err != nil {
			t.Fatalf("StreamRecordReturns: %v", err)
		}
		expectFinalAckAfterSendFails(t, frames, acks, &addonpb.RecordReturnFrame{ReturnId: "consumer-msg-10"}, "consumer-msg-9")

		delivered := make(chan struct{})
		go func() {
			frames <- &addonpb.RecordReturnFrame{ReturnId: "consumer-msg-11"}
			close(delivered)
		}()
		synctest.Wait()
		select {
		case <-delivered:
		default:
			t.Fatal("return send blocked after the stream ended")
		}
		close(frames)
	})
}

func TestRelayRecordsKeepsTakingWatermarksAfterSendFails(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &grpcClient{client: departedPeerClient{records: []*addonpb.AddonRecordFrame{
			{Seq: 1, Payload: []byte("a")},
			{Seq: 2, Payload: []byte("b")},
		}}}

		frames, acks, err := client.RelayRecords(t.Context())
		if err != nil {
			t.Fatalf("RelayRecords: %v", err)
		}
		for _, want := range []uint64{1, 2} {
			got, ok := <-frames
			if !ok || got.GetSeq() != want {
				t.Fatalf("record = %v (open %v), want seq %d", got, ok, want)
			}
			delivered := make(chan struct{})
			go func() {
				acks <- want
				close(delivered)
			}()
			synctest.Wait()
			select {
			case <-delivered:
			default:
				t.Fatalf("watermark %d blocked after the send failed", want)
			}
		}
		if extra, ok := <-frames; ok {
			t.Fatalf("unexpected record %v after the peer left", extra)
		}
		close(acks)
	})
}
