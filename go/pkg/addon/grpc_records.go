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
	"context"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

var (
	_ MediaDigestClient  = (*grpcClient)(nil)
	_ RecordRelayClient  = (*grpcClient)(nil)
	_ RecordReturnClient = (*grpcClient)(nil)
)

// recvInto forwards every message recv yields onto out until recv fails or ctx
// is done, then closes out. It is the receive half of each adapter below.
func recvInto[M any, T any](ctx context.Context, recv func() (M, error), pick func(M) T, out chan<- T) {
	defer close(out)
	for {
		msg, err := recv()
		if err != nil {
			return
		}
		select {
		case out <- pick(msg):
		case <-ctx.Done():
			return
		}
	}
}

// sendFrom writes every value from in with send until in is closed, send fails,
// or ctx is done. Closing in half-closes the stream through closeSend.
func sendFrom[T any](ctx context.Context, in <-chan T, send func(T) error, closeSend func() error) error {
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case value, ok := <-in:
			if !ok {
				if closeSend != nil {
					_ = closeSend()
				}
				return nil
			}
			if err := send(value); err != nil {
				return err
			}
		}
	}
}

// discardUntilDone consumes in until it is closed or ctx is done, so a caller
// still writing after the stream failed is not blocked.
func discardUntilDone[T any](ctx context.Context, in <-chan T) {
	for {
		select {
		case <-ctx.Done():
			return
		case _, ok := <-in:
			if !ok {
				return
			}
		}
	}
}

func identity[T any](value T) T { return value }

// StreamMediaDigests bridges the generated bidi stream to the optional
// MediaDigestSink contract. Add-ons without media-digest-feed:v1 report
// UNIMPLEMENTED so a misdirected agent fails loudly.
func (s *grpcServer) StreamMediaDigests(stream addonpb.AddonService_StreamMediaDigestsServer) error {
	sink, ok := s.impl.(MediaDigestSink)
	if !ok {
		return status.Error(codes.Unimplemented, "add-on does not implement "+CapabilityMediaDigestFeedV1)
	}

	ctx := stream.Context()
	frames := make(chan *addonpb.MediaDigestFrame)
	go recvInto(ctx, stream.Recv, identity[*addonpb.MediaDigestFrame], frames)

	acks, err := sink.StreamMediaDigests(ctx, frames)
	if err != nil {
		return err
	}
	return sendFrom(ctx, acks, func(ack uint64) error {
		return stream.Send(&addonpb.MediaDigestAck{AckedFrameId: ack})
	}, nil)
}

// RelayRecords bridges the generated bidi stream to the optional
// RecordRelaySource contract. Frames that break the contract end the stream with
// INVALID_ARGUMENT before they reach the agent.
func (s *grpcServer) RelayRecords(stream addonpb.AddonService_RelayRecordsServer) error {
	source, ok := s.impl.(RecordRelaySource)
	if !ok {
		return status.Error(codes.Unimplemented, "add-on does not implement "+CapabilityRecordRelayV1)
	}

	ctx := stream.Context()
	acks := make(chan uint64)
	go recvInto(ctx, stream.Recv, (*addonpb.RecordRelayAck).GetAckedSeq, acks)

	frames, err := source.RelayRecords(ctx, acks)
	if err != nil {
		return err
	}
	var lastSeq uint64
	return sendFrom(ctx, frames, func(frame *addonpb.AddonRecordFrame) error {
		if err := validateAddonRecordFrame(frame); err != nil {
			return status.Error(codes.InvalidArgument, err.Error())
		}
		if frame.GetSeq() <= lastSeq {
			return status.Errorf(codes.InvalidArgument, "%v: seq %d does not follow seq %d",
				errAddonRecordFrame, frame.GetSeq(), lastSeq)
		}
		lastSeq = frame.GetSeq()
		return stream.Send(frame)
	}, nil)
}

// StreamRecordReturns bridges the generated bidi stream to the optional
// RecordReturnSink contract.
func (s *grpcServer) StreamRecordReturns(stream addonpb.AddonService_StreamRecordReturnsServer) error {
	sink, ok := s.impl.(RecordReturnSink)
	if !ok {
		return status.Error(codes.Unimplemented, "add-on does not implement "+CapabilityRecordReturnV1)
	}

	ctx := stream.Context()
	frames := make(chan *addonpb.RecordReturnFrame)
	go recvInto(ctx, stream.Recv, identity[*addonpb.RecordReturnFrame], frames)

	acks, err := sink.StreamRecordReturns(ctx, frames)
	if err != nil {
		return err
	}
	return sendFrom(ctx, acks, func(returnID string) error {
		return stream.Send(&addonpb.RecordReturnAck{ReturnId: returnID})
	}, nil)
}

// StreamMediaDigests opens the digest feed against the remote add-on. The
// returned frames channel is unbuffered: the caller owns the feed bound and must
// select on it without blocking the relay.
func (c *grpcClient) StreamMediaDigests(ctx context.Context) (chan<- *addonpb.MediaDigestFrame, <-chan uint64, error) {
	streamCtx, cancel := context.WithCancel(ctx)
	stream, err := c.client.StreamMediaDigests(streamCtx)
	if err != nil {
		cancel()
		return nil, nil, err
	}

	frames := make(chan *addonpb.MediaDigestFrame)
	go func() {
		if err := sendFrom(streamCtx, frames, stream.Send, stream.CloseSend); err != nil {
			if streamCtx.Err() == nil {
				c.emitStreamLoss(ctx, StreamNameMediaDigests, StreamOperationSend, err)
			}
			discardUntilDone(ctx, frames)
		}
	}()

	acks := make(chan uint64)
	go func() {
		defer cancel()
		recvInto(streamCtx, lossReporting(ctx, c, StreamNameMediaDigestAcks, stream.Recv),
			(*addonpb.MediaDigestAck).GetAckedFrameId, acks)
	}()

	return frames, acks, nil
}

// RelayRecords opens the record relay against the remote add-on. The caller
// sends a cumulative watermark on acks only after the records are in the edge
// spool, and closes acks to half-close the send direction.
func (c *grpcClient) RelayRecords(ctx context.Context) (<-chan *addonpb.AddonRecordFrame, chan<- uint64, error) {
	stream, err := c.client.RelayRecords(ctx)
	if err != nil {
		return nil, nil, err
	}

	frames := make(chan *addonpb.AddonRecordFrame)
	go recvInto(ctx, lossReporting(ctx, c, StreamNameRecordRelay, stream.Recv), identity[*addonpb.AddonRecordFrame], frames)

	acks := make(chan uint64)
	go func() {
		send := func(watermark uint64) error {
			return stream.Send(&addonpb.RecordRelayAck{AckedSeq: watermark})
		}
		if err := sendFrom(ctx, acks, send, stream.CloseSend); err != nil && ctx.Err() == nil {
			c.emitStreamLoss(ctx, StreamNameRecordRelay, StreamOperationSend, err)
			discardUntilDone(ctx, acks)
		}
	}()

	return frames, acks, nil
}

// StreamRecordReturns opens the return stream against the remote add-on. The
// returned frames channel is unbuffered; the caller bounds unacked returns.
func (c *grpcClient) StreamRecordReturns(ctx context.Context) (chan<- *addonpb.RecordReturnFrame, <-chan string, error) {
	streamCtx, cancel := context.WithCancel(ctx)
	stream, err := c.client.StreamRecordReturns(streamCtx)
	if err != nil {
		cancel()
		return nil, nil, err
	}

	frames := make(chan *addonpb.RecordReturnFrame)
	go func() {
		if err := sendFrom(streamCtx, frames, stream.Send, stream.CloseSend); err != nil {
			if streamCtx.Err() == nil {
				c.emitStreamLoss(ctx, StreamNameRecordReturns, StreamOperationSend, err)
			}
			discardUntilDone(ctx, frames)
		}
	}()

	acks := make(chan string)
	go func() {
		defer cancel()
		recvInto(streamCtx, lossReporting(ctx, c, StreamNameRecordReturnAcks, stream.Recv),
			(*addonpb.RecordReturnAck).GetReturnId, acks)
	}()

	return frames, acks, nil
}

// lossReporting wraps a stream receive so its terminal error is reported as a
// StreamLossEvent before the receive loop ends.
func lossReporting[M any](ctx context.Context, c *grpcClient, name string, recv func() (M, error)) func() (M, error) {
	return func() (M, error) {
		msg, err := recv()
		if err != nil {
			c.emitStreamLoss(ctx, name, StreamOperationRecv, err)
		}
		return msg, err
	}
}
