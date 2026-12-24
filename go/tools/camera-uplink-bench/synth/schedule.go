package synth

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
)

// Profile is the load shape of a run.
type Profile string

const (
	// ProfileUniform gives every camera 4 Mb/s and spreads the keyframes.
	ProfileUniform Profile = "uniform"
	// ProfileMixed gives cameras 1 to 12 Mb/s, 4 Mb/s on average.
	ProfileMixed Profile = "mixed"
	// ProfileAligned is ProfileUniform with every keyframe at the same moment.
	ProfileAligned Profile = "aligned"

	uniformKbps = 4000
	gopDuration = FramesPerGOP * FrameInterval

	// BlockedPrefix starts the relay session id of a camera whose consumer on core
	// hangs. The core bench node looks for it.
	BlockedPrefix = "blocked-"
)

// ErrUnknownProfile names a profile that does not exist.
var ErrUnknownProfile = errors.New("unknown load profile")

// Plan is the load of one run.
type Plan struct {
	Profile Profile
	Cameras int
	// BlockedEvery marks every nth camera as blocked; 0 blocks none.
	BlockedEvery int
}

// Validate reports a profile the generator does not know.
func (p Plan) Validate() error {
	switch p.Profile {
	case ProfileUniform, ProfileMixed, ProfileAligned:
		return nil
	default:
		return fmt.Errorf("%w: %q", ErrUnknownProfile, p.Profile)
	}
}

// Kbps is the camera's bit rate. Ten mixed cameras average 4 Mb/s.
func (p Plan) Kbps(camera uint32) int {
	if p.Profile != ProfileMixed {
		return uniformKbps
	}
	mixed := [...]int{1000, 4000, 2000, 12000, 3000, 1000, 8000, 2000, 4000, 3000}
	return mixed[int(camera)%len(mixed)]
}

// SessionID names the camera's relay session.
func (p Plan) SessionID(camera uint32) string {
	id := fmt.Sprintf("uplink-%05d", camera)
	if p.BlockedEvery > 0 && int(camera)%p.BlockedEvery == p.BlockedEvery-1 {
		return BlockedPrefix + id
	}
	return id
}

// Blocked reports whether a relay session id belongs to a blocked camera.
func Blocked(sessionID string) bool { return strings.HasPrefix(sessionID, BlockedPrefix) }

// offset is the camera's place in the two-second GOP.
func (p Plan) offset(camera uint32) time.Duration {
	if p.Profile == ProfileAligned {
		return 0
	}
	return gopDuration * time.Duration(camera) / time.Duration(p.Cameras)
}

// Camera produces one camera's frames at the times the plan wants them.
type Camera struct {
	encoder *Encoder
	first   time.Time
	number  uint64
}

// Camera starts the camera's schedule at start plus its place in the GOP.
func (p Plan) Camera(camera uint32, start time.Time) *Camera {
	return &Camera{encoder: NewEncoder(camera, p.Kbps(camera)), first: start.Add(p.offset(camera))}
}

// Next waits until the next frame is due. A caller that is late gets the frame at
// once: the schedule neither slips nor skips.
func (c *Camera) Next(ctx context.Context) (Frame, Tag, error) {
	due := c.first.Add(time.Duration(c.number) * FrameInterval)
	timer := time.NewTimer(time.Until(due))
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return Frame{}, Tag{}, ctx.Err()
	case <-timer.C:
	}
	tag := Tag{Camera: c.encoder.camera, Number: c.number, Due: due}
	c.number++
	return c.encoder.Encode(tag.Number, due), tag, nil
}
