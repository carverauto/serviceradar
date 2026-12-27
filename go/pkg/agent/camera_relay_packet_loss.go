/*
 * Copyright 2025 Carver Automation Corporation.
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
	"fmt"
	"strings"
	"time"

	"github.com/bluenviron/gortsplib/v5/pkg/format/rtph264"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

// cameraRelayNumbering numbers a relay's chunks from 1. The recorder learns
// that video is missing only from a skipped number, so every loss after the
// first chunk must skip at least one. How many are skipped is not a frame
// count: nobody knows how many frames the lost packets carried.
type cameraRelayNumbering struct {
	last      uint64
	rtpLast   uint16
	rtpActive bool
}

// started reports whether a chunk was numbered. Whatever the relay discards
// before that is not a gap in it.
func (n *cameraRelayNumbering) started() bool { return n.last > 0 }

func (n *cameraRelayNumbering) next() uint64 {
	n.last++
	return n.last
}

func (n *cameraRelayNumbering) skip() {
	if n.started() {
		n.last++
	}
}

// cameraRelayRTPOrder is how an RTP packet's sequence number follows the one
// handled before it.
type cameraRelayRTPOrder int

const (
	cameraRelayRTPNext cameraRelayRTPOrder = iota
	cameraRelayRTPRepeat
	cameraRelayRTPLoss
)

// observeRTP records an RTP sequence number and reports whether it repeats the
// one before, follows missing packets, or neither. The first packet of a
// stream is neither.
func (n *cameraRelayNumbering) observeRTP(rtpSequence uint16) cameraRelayRTPOrder {
	step := rtpSequence - n.rtpLast
	active := n.rtpActive
	n.rtpLast, n.rtpActive = rtpSequence, true
	switch {
	case !active:
		return cameraRelayRTPNext
	case step == 0:
		return cameraRelayRTPRepeat
	case step > 1:
		return cameraRelayRTPLoss
	}
	return cameraRelayRTPNext
}

// handleCameraRelayH264DecodeError handles an error from rtph264.Decoder.Decode2.
// Incomplete frames wait for more packets; recoverable packet loss closes the
// keyframe gate and skips a chunk number; unrecoverable errors and resync
// timeouts fail the relay stream.
func handleCameraRelayH264DecodeError(
	decodeErr error,
	numbering *cameraRelayNumbering,
	gate *cameraRelayKeyframeGate,
	stream *rtspCameraRelayStream,
	relaySessionID string,
	log logger.Logger,
) {
	// A fragment without its start is normal when joining a camera
	// mid-frame, and the rest of a damaged frame after that.
	orphanFragment := errors.Is(decodeErr, rtph264.ErrNonStartingPacketAndNoPrevious)
	if errors.Is(decodeErr, rtph264.ErrMorePacketsNeeded) || (orphanFragment && !numbering.started()) {
		return
	}
	if orphanFragment || isRecoverableH264PacketLoss(decodeErr) {
		now := time.Now()
		firstLoss, resyncElapsed := gate.notePacketLoss(now)
		if firstLoss {
			numbering.skip()
			log.Warn().
				Err(decodeErr).
				Str("relay_session_id", relaySessionID).
				Msg("Camera relay RTSP packet loss; waiting for next H264 keyframe")
		}
		if resyncElapsed >= cameraRelayFirstKeyframeTimeout {
			stream.fail(fmt.Errorf("%w: decode h264 access unit: %w", errCameraRelayMediaDecodeFailed, decodeErr))
		}
		return
	}

	stream.fail(fmt.Errorf("%w: decode h264 access unit: %w", errCameraRelayMediaDecodeFailed, decodeErr))
}

// isRecoverableH264PacketLoss reports whether err is one of gortsplib's
// fragmented FU-A packet-loss discard errors (missing sequence number or
// trailing non-starting FU-A fragment after a discarded frame). Rather than
// tearing down the relay session on transient jitter or replayer wraparound,
// the receiver drops the broken GOP and resyncs on the next IDR.
func isRecoverableH264PacketLoss(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "discarding frame since a RTP packet is missing") ||
		strings.Contains(msg, "invalid FU-A packet (non-starting)")
}
