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

package sender

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"fmt"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// sendUnresolved streams every unresolved spool record up to the granted
// credit window, updating sess bookkeeping as it goes. Record bodies are read
// off disk one at a time and the scan stops once the window is exhausted, so a
// small credit window never reads a large backlog (spool.ScanFrom's contract).
func (s *Sender) sendUnresolved(
	stream grpc.BidiStreamingClient[edgev1.EdgeRecordClientMessage, edgev1.EdgeRecordServerMessage],
	sess *edgerecord.Session,
	ack *edgev1.EdgeRecordLaneOpenAck,
) ([]uint64, bool, error) {
	var (
		sent          []uint64
		framesUsed    uint32
		bytesUsed     uint64
		sendErr       error
		hadUnresolved bool
	)

	scanErr := s.spool.ScanFrom(0, func(rec spool.Record) bool {
		hadUnresolved = true
		if framesUsed >= ack.GetGrantedFrameCredits() {
			return false
		}
		if bytesUsed+uint64(len(rec.Body)) > ack.GetGrantedByteCredits() {
			return false
		}

		if s.cfg.RequireDeliveryGrant && !s.holdsCurrentGrant(rec, time.Now()) {
			sendErr = fmt.Errorf("%w: seq=%d", ErrDeliveryGrantRequired, rec.Sequence)
			return false
		}
		frame := buildFrame(s.cfg.SpoolID, rec)
		frame.DeliveryCapability = s.grantFor(rec)
		if err := edgerecord.ValidateDeliveryFrame(frame, false); err != nil {
			sendErr = fmt.Errorf("sender: built frame failed local validation: %w", err)
			return false
		}
		if err := stream.Send(&edgev1.EdgeRecordClientMessage{
			Payload: &edgev1.EdgeRecordClientMessage_DeliveryFrame{DeliveryFrame: frame},
		}); err != nil {
			sendErr = fmt.Errorf("sender: send delivery_frame seq=%d: %w", rec.Sequence, err)
			return false
		}

		sess.SentEvents[rec.Sequence] = rec.EventID
		sess.HighestSent = rec.Sequence
		sess.NextSequence = rec.Sequence + 1
		framesUsed++
		bytesUsed += uint64(len(rec.Body))
		sent = append(sent, rec.Sequence)
		return true
	})
	if scanErr != nil {
		return sent, hadUnresolved, fmt.Errorf("sender: scan spool: %w", scanErr)
	}
	if sendErr != nil {
		return sent, hadUnresolved, sendErr
	}

	return sent, hadUnresolved, nil
}

func buildFrame(spoolID []byte, rec spool.Record) *edgev1.EdgeDeliveryFrameV1 {
	sum := sha256.Sum256(rec.Body)
	return &edgev1.EdgeDeliveryFrameV1{
		SpoolId:      spoolID,
		Sequence:     rec.Sequence,
		RecordSha256: sum[:],
		RecordBytes:  rec.Body,
	}
}

// drainAcks reads dispositions until every sent sequence is resolved, the
// stream ends, or ctx is canceled. Optional durable disposition evidence precedes
// the local resolved watermark.
func (s *Sender) drainAcks(
	ctx context.Context,
	stream grpc.BidiStreamingClient[edgev1.EdgeRecordClientMessage, edgev1.EdgeRecordServerMessage],
	sess *edgerecord.Session,
) ([]*edgev1.EdgeRecordDisposition, error) {
	var dispositions []*edgev1.EdgeRecordDisposition

	for sess.ResolvedThrough < sess.HighestSent {
		if err := ctx.Err(); err != nil {
			return dispositions, fmt.Errorf("sender: %w waiting for ack", err)
		}

		msg, err := stream.Recv()
		if err != nil {
			return dispositions, fmt.Errorf("sender: recv ack: %w", err)
		}
		if err := edgerecord.ValidateServerMessage(msg); err != nil {
			return dispositions, fmt.Errorf("sender: ack envelope: %w", err)
		}
		ack := msg.GetAck()
		if ack == nil {
			return dispositions, fmt.Errorf("%w: expected ack, got %T", ErrUnexpectedPayload, msg.GetPayload())
		}
		validated, err := edgerecord.ValidateAckEvidence(ack, *sess, 0, 0)
		if err != nil {
			return dispositions, s.ackError(ack, sess, err)
		}
		if err := s.persistAcknowledgement(validated); err != nil {
			return dispositions, err
		}

		dispositions = append(dispositions, ack.GetDispositions()...)
		// Advance the session only after any required local durability barrier.
		sess.ResolvedThrough = ack.GetResolvedThroughSequence()
	}

	return dispositions, nil
}

// Only a noncontiguous disposition at a known coverage slot diagnoses a wedge.
// Other malformed acknowledgements retain their ordinary validation error.
func (s *Sender) ackError(ack *edgev1.EdgeDeliveryAckV1, sess *edgerecord.Session, err error) error {
	if errors.Is(err, edgerecord.ErrDisposition) {
		for i, disposition := range ack.GetDispositions() {
			expected := sess.ResolvedThrough + 1 + uint64(i)
			if disposition.GetSequence() != expected {
				if slot, ok := s.spool.CoverageGap(expected); ok && disposition.GetSequence() > expected {
					return &CoverageGapError{Slot: slot, ResolvedThrough: sess.ResolvedThrough, Err: err}
				}
				break
			}
		}
	}
	return fmt.Errorf("sender: ack: %w", err)
}

func (s *Sender) persistAcknowledgement(validated *edgerecord.ValidatedAck) error {
	ack, session, err := validated.Snapshot()
	if err != nil {
		return err
	}
	if s.cfg.BeforeResolve != nil {
		if err := s.cfg.BeforeResolve(validated); err != nil {
			return fmt.Errorf("sender: persist recovery receipt: %w", err)
		}
	}
	if err := s.relocateLate(ack, session.ResolvedThrough); err != nil {
		return err
	}
	if !s.cfg.PersistAcknowledgements || ack.GetResolvedThroughSequence() <= session.ResolvedThrough {
		return nil
	}
	evidence, err := proto.MarshalOptions{Deterministic: true}.Marshal(resolvingPrefix(ack))
	if err != nil {
		return err
	}
	if err := s.spool.ResolveWithEvidence(ack.GetResolvedThroughSequence(), evidence); err != nil {
		return fmt.Errorf("sender: persist terminal acknowledgement: %w", err)
	}
	return nil
}

// relocateLate hands every record of the resolving prefix that the gateway
// resolved LATE_ADMISSION_REQUIRED to late storage before the prefix is persisted.
// Without a Relocate hook such a disposition is refused: this agent did not
// advertise late admission, so a gateway sending it would strand the record.
func (s *Sender) relocateLate(ack *edgev1.EdgeDeliveryAckV1, resolvedThrough uint64) error {
	var wanted map[uint64]bool
	for _, d := range resolvingPrefix(ack).GetDispositions() {
		if d.GetSequence() <= resolvedThrough || d.GetRejectionCode() != edgerecord.RejectionLateAdmissionRequired ||
			d.GetKind() != edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_PERMANENT {
			continue
		}
		if wanted == nil {
			wanted = make(map[uint64]bool)
		}
		wanted[d.GetSequence()] = true
	}
	if len(wanted) == 0 {
		return nil
	}
	if s.cfg.Relocate == nil {
		return fmt.Errorf("%w: LATE_ADMISSION_REQUIRED without late admission", ErrUnexpectedPayload)
	}
	var relocateErr error
	scanErr := s.spool.ScanFrom(resolvedThrough, func(rec spool.Record) bool {
		if !wanted[rec.Sequence] {
			return rec.Sequence < ack.GetResolvedThroughSequence()
		}
		delete(wanted, rec.Sequence)
		if relocateErr = s.cfg.Relocate(rec); relocateErr != nil {
			return false
		}
		return len(wanted) > 0
	})
	if err := errors.Join(scanErr, relocateErr); err != nil {
		return fmt.Errorf("sender: relocate late record: %w", err)
	}
	if len(wanted) > 0 {
		return fmt.Errorf("%w: LATE_ADMISSION_REQUIRED for a record this lane does not hold", ErrUnexpectedPayload)
	}
	return nil
}

// resolvingPrefix is the acknowledgement this lane persists: everything at or
// below resolved_through_sequence. ValidateAck also accepts retryable
// dispositions past the watermark; they resolve nothing, their records stay
// unresolved and are re-sent, and persisting them would spend terminal evidence
// credit the resolved records did not prepay and keep reclaim from proving the
// prefix accepted.
func resolvingPrefix(ack *edgev1.EdgeDeliveryAckV1) *edgev1.EdgeDeliveryAckV1 {
	through := ack.GetResolvedThroughSequence()
	trimmed := false
	for _, d := range ack.GetDispositions() {
		if d.GetSequence() > through {
			trimmed = true
			break
		}
	}
	if !trimmed {
		return ack
	}
	prefix := proto.Clone(ack).(*edgev1.EdgeDeliveryAckV1)
	prefix.Dispositions = prefix.Dispositions[:0]
	for _, d := range ack.GetDispositions() {
		if d.GetSequence() <= through {
			prefix.Dispositions = append(prefix.Dispositions, proto.Clone(d).(*edgev1.EdgeRecordDisposition))
		}
	}
	return prefix
}

func randomNonce() ([]byte, error) {
	b := make([]byte, sessionNonceBytes)
	if _, err := rand.Read(b); err != nil {
		return nil, err
	}
	return b, nil
}
