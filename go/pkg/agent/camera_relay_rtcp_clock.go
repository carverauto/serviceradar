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
	"sync"
	"time"

	"github.com/pion/rtcp"
)

const (
	// ntpEpochOffsetSeconds is the difference between the NTP epoch (1900-01-01)
	// and the Unix epoch (1970-01-01) in seconds.
	ntpEpochOffsetSeconds = 2208988800

	// cameraRelayRTCPMaxAge bounds how long an RTCP Sender Report stays valid
	// before the stream falls back to unknown UTC mapping.
	cameraRelayRTCPMaxAge = 30 * time.Second

	// cameraRelayRTCPMaxSkew rejects cameras whose NTP clock is unconfigured
	// (e.g., 1970/2000 default clock) or wildly skewed relative to agent UTC.
	cameraRelayRTCPMaxSkew = 60 * time.Second

	// cameraRelayRTCPMaxStepDrift rejects abrupt camera clock steps between
	// consecutive RTCP Sender Reports.
	cameraRelayRTCPMaxStepDrift = 500 * time.Millisecond

	// cameraRelayRTCPBaseUncertaintyUsec is the conservative base jitter bound
	// covering RTP/RTCP framing and camera buffering delay.
	cameraRelayRTCPBaseUncertaintyUsec uint64 = 50_000

	// cameraRelayRTCPDriftPPM adds conservative oscillator drift uncertainty per
	// second elapsed since the last valid RTCP Sender Report.
	cameraRelayRTCPDriftPPM uint64 = 200

	// cameraRelayRTCPMaxUncertaintyUsec caps the emitted uncertainty bound.
	cameraRelayRTCPMaxUncertaintyUsec uint64 = 500_000
)

type cameraRelayRTCPClock struct {
	mu           sync.Mutex
	ssrc         uint32
	hasValidSR   bool
	srNTPTime    time.Time
	srReceivedAt time.Time
	lastStepSkew time.Duration
	maxAge       time.Duration
	maxSkew      time.Duration
	maxStepDrift time.Duration
}

func newCameraRelayRTCPClock() *cameraRelayRTCPClock {
	return &cameraRelayRTCPClock{
		maxAge:       cameraRelayRTCPMaxAge,
		maxSkew:      cameraRelayRTCPMaxSkew,
		maxStepDrift: cameraRelayRTCPMaxStepDrift,
	}
}

func ntp64ToTime(ntpTime uint64) (time.Time, bool) {
	secs := ntpTime >> 32
	if secs < ntpEpochOffsetSeconds {
		return time.Time{}, false
	}
	unixSecs := int64(secs - ntpEpochOffsetSeconds)
	frac := ntpTime & 0xffffffff
	nanos := int64((frac * 1_000_000_000) >> 32)
	return time.Unix(unixSecs, nanos).UTC(), true
}

func absDuration(d time.Duration) time.Duration {
	if d < 0 {
		return -d
	}
	return d
}

// ObserveSR validates an incoming RTCP Sender Report against agent UTC wallclock
// and prior SR continuity. Unplausible or jumped SRs invalidate the mapping
// rather than allowing gortsplib's unconditional NTP overwrite to emit bogus UTC.
func (c *cameraRelayRTCPClock) ObserveSR(sr *rtcp.SenderReport, receivedAt time.Time) {
	if c == nil || sr == nil {
		return
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	ntpTime, ok := ntp64ToTime(sr.NTPTime)
	if !ok {
		c.invalidateLocked()
		return
	}

	if absDuration(ntpTime.Sub(receivedAt)) > c.maxSkew {
		c.invalidateLocked()
		return
	}

	if c.hasValidSR && c.ssrc == sr.SSRC {
		elapsedWall := receivedAt.Sub(c.srReceivedAt)
		elapsedNTP := ntpTime.Sub(c.srNTPTime)
		if elapsedWall < 0 {
			c.invalidateLocked()
			return
		}
		stepDrift := absDuration(elapsedNTP - elapsedWall)
		if stepDrift > c.maxStepDrift {
			// An abrupt camera clock step invalidates the mapping until the
			// next consistent SR re-establishes a steady baseline.
			c.invalidateLocked()
			return
		}
		c.lastStepSkew = stepDrift
	} else {
		c.lastStepSkew = 0
	}

	c.ssrc = sr.SSRC
	c.hasValidSR = true
	c.srNTPTime = ntpTime
	c.srReceivedAt = receivedAt
}

func (c *cameraRelayRTCPClock) invalidateLocked() {
	c.hasValidSR = false
	c.srNTPTime = time.Time{}
	c.srReceivedAt = time.Time{}
	c.lastStepSkew = 0
}

// Stamp returns a bounded camera UTC timestamp (in Unix microseconds) and
// conservative uncertainty bound when the track has a fresh, plausible RTCP SR
// matching pktSSRC and gortsplib resolved packetNTP.
func (c *cameraRelayRTCPClock) Stamp(
	pktSSRC uint32,
	packetNTP time.Time,
	hasPacketNTP bool,
	now time.Time,
) (int64, uint64, bool) {
	if c == nil || !hasPacketNTP || packetNTP.IsZero() {
		return 0, 0, false
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if !c.hasValidSR || c.ssrc != pktSSRC {
		return 0, 0, false
	}

	age := now.Sub(c.srReceivedAt)
	if age < 0 || age > c.maxAge {
		return 0, 0, false
	}

	if absDuration(packetNTP.Sub(now)) > c.maxSkew {
		return 0, 0, false
	}

	driftUsec := uint64(age.Seconds() * float64(cameraRelayRTCPDriftPPM))
	stepUsec := uint64(c.lastStepSkew.Microseconds())
	uncertaintyUsec := cameraRelayRTCPBaseUncertaintyUsec + driftUsec + stepUsec
	if uncertaintyUsec > cameraRelayRTCPMaxUncertaintyUsec {
		return 0, 0, false
	}

	return packetNTP.UTC().UnixMicro(), uncertaintyUsec, true
}
