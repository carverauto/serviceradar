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
	"testing"
	"time"

	"github.com/pion/rtcp"
)

func timeToNTP64(t time.Time) uint64 {
	u := t.UTC()
	secs := uint64(u.Unix() + ntpEpochOffsetSeconds)
	frac := (uint64(u.Nanosecond()) << 32) / 1_000_000_000
	return (secs << 32) | (frac & 0xffffffff)
}

func TestCameraRelayRTCPClockValidAndFresh(t *testing.T) {
	t.Parallel()

	clock := newCameraRelayRTCPClock()
	base := time.Date(2026, 12, 22, 1, 0, 0, 0, time.UTC)

	clock.ObserveSR(&rtcp.SenderReport{
		SSRC:    0x12345678,
		NTPTime: timeToNTP64(base.Add(-20 * time.Millisecond)),
	}, base)

	pktNTP := base.Add(5 * time.Second)
	utcUsec, uncUsec, ok := clock.Stamp(0x12345678, pktNTP, true, base.Add(5*time.Second))
	if !ok {
		t.Fatalf("expected valid bounded UTC stamp")
	}
	if utcUsec != pktNTP.UnixMicro() {
		t.Fatalf("utcUsec = %d, want %d", utcUsec, pktNTP.UnixMicro())
	}
	// 50ms base + 5s * 200 ppm = 51_000 us
	if uncUsec != 51_000 {
		t.Fatalf("uncUsec = %d, want 51000", uncUsec)
	}

	// Wrong SSRC is rejected.
	if _, _, ok := clock.Stamp(0x99999999, pktNTP, true, base.Add(5*time.Second)); ok {
		t.Fatalf("expected SSRC mismatch to be rejected")
	}

	// Stale SR (>30s) falls back to unknown.
	if _, _, ok := clock.Stamp(0x12345678, base.Add(31*time.Second), true, base.Add(31*time.Second)); ok {
		t.Fatalf("expected stale SR to be rejected")
	}
}

func TestCameraRelayRTCPClockRejectsSkewAndJumps(t *testing.T) {
	t.Parallel()

	clock := newCameraRelayRTCPClock()
	base := time.Date(2026, 12, 22, 1, 0, 0, 0, time.UTC)

	// Unconfigured camera clock (year 2000) is rejected.
	clock.ObserveSR(&rtcp.SenderReport{
		SSRC:    1,
		NTPTime: timeToNTP64(time.Date(2000, 1, 1, 0, 0, 0, 0, time.UTC)),
	}, base)
	if _, _, ok := clock.Stamp(1, base, true, base); ok {
		t.Fatalf("expected skewed camera clock to be rejected")
	}

	// Establish valid baseline.
	clock.ObserveSR(&rtcp.SenderReport{
		SSRC:    1,
		NTPTime: timeToNTP64(base),
	}, base)
	if _, _, ok := clock.Stamp(1, base.Add(time.Second), true, base.Add(time.Second)); !ok {
		t.Fatalf("expected valid baseline after plausible SR")
	}

	// Consistent second SR keeps mapping valid and folds step skew into uncertainty.
	clock.ObserveSR(&rtcp.SenderReport{
		SSRC:    1,
		NTPTime: timeToNTP64(base.Add(5*time.Second + 10*time.Millisecond)),
	}, base.Add(5*time.Second))
	_, uncUsec, ok := clock.Stamp(1, base.Add(6*time.Second), true, base.Add(6*time.Second))
	if !ok {
		t.Fatalf("expected consistent second SR to remain valid")
	}
	if uncUsec < 60_000 {
		t.Fatalf("expected step skew folded into uncertainty, got %d", uncUsec)
	}

	// Abrupt 3-second clock jump invalidates mapping immediately.
	clock.ObserveSR(&rtcp.SenderReport{
		SSRC:    1,
		NTPTime: timeToNTP64(base.Add(13 * time.Second)),
	}, base.Add(10*time.Second))
	if _, _, ok := clock.Stamp(1, base.Add(13*time.Second), true, base.Add(10*time.Second)); ok {
		t.Fatalf("expected abrupt NTP jump to invalidate mapping")
	}
}

func TestBuildMediaChunkPropagatesCameraUTC(t *testing.T) {
	t.Parallel()

	spec := cameraRelaySessionSpec{
		RelaySessionID: "rel-1",
		MediaIngestID:  "ing-1",
		AgentID:        "agent-1",
		CodecHint:      "h264",
	}
	chunk := &cameraRelayChunk{
		TrackID:                  "video",
		Payload:                  []byte{0, 0, 0, 1, 0x65},
		Sequence:                 1,
		PTS:                      90_000,
		DTS:                      90_000,
		Keyframe:                 true,
		Codec:                    "h264",
		PayloadFormat:            "annexb",
		HasCameraUTC:             true,
		CameraUTCUsec:            1_766_365_200_000_000,
		CameraUTCUncertaintyUsec: 55_000,
	}

	pb := buildMediaChunk(spec, chunk)
	if !pb.GetHasCameraUtc() || pb.GetCameraUtcUsec() != chunk.CameraUTCUsec || pb.GetCameraUtcUncertaintyUsec() != 55_000 {
		t.Fatalf("unexpected proto camera UTC fields: has=%v utc=%d unc=%d",
			pb.GetHasCameraUtc(), pb.GetCameraUtcUsec(), pb.GetCameraUtcUncertaintyUsec())
	}
}
