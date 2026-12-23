package onvifreplayer

import (
	"encoding/binary"
	"errors"
	"io"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ProfilePlaybackState describes the current playback position of one profile publisher.
type ProfilePlaybackState struct {
	Token          string `json:"token"`
	Path           string `json:"path"`
	ClipDurationUs int64  `json:"clip_duration_us"`
	OutTimeUs      int64  `json:"out_time_us"`
	ClipPositionUs int64  `json:"clip_position_us"`
	LoopIndex      int64  `json:"loop_index"`
	StartedAt      string `json:"started_at,omitempty"`
	UpdatedAt      string `json:"updated_at,omitempty"`
}

// PlaybackStateSnapshot is the JSON payload returned by GET /playback/state.
type PlaybackStateSnapshot struct {
	Service   string                 `json:"service"`
	NowUnixUs int64                  `json:"now_unix_us"`
	Profiles  []ProfilePlaybackState `json:"profiles"`
}

// PlaybackTracker tracks live ffmpeg progress for each configured profile.
type PlaybackTracker struct {
	mu       sync.RWMutex
	order    []string
	profiles map[string]*profilePlayback
}

type profilePlayback struct {
	token          string
	path           string
	clipDurationUs int64
	outTimeUs      int64
	startedAt      time.Time
	updatedAt      time.Time
}

// NewPlaybackTracker initializes playback tracking for the configured profiles.
func NewPlaybackTracker(profiles []ProfileSpec) *PlaybackTracker {
	t := &PlaybackTracker{
		order:    make([]string, 0, len(profiles)),
		profiles: make(map[string]*profilePlayback, len(profiles)),
	}
	for _, p := range profiles {
		durUs := p.ClipDurationMs * 1000
		if durUs <= 0 && p.ClipPath != "" {
			if d, err := ProbeMP4Duration(p.ClipPath); err == nil && d > 0 {
				durUs = d.Microseconds()
			}
		}
		t.order = append(t.order, p.Path)
		t.profiles[p.Path] = &profilePlayback{
			token:          p.Token,
			path:           p.Path,
			clipDurationUs: durUs,
		}
	}
	return t
}

// MarkStarted records when a profile publisher started.
func (t *PlaybackTracker) MarkStarted(path string, at time.Time) {
	if t == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if p, ok := t.profiles[path]; ok {
		p.startedAt = at.UTC()
		p.outTimeUs = 0
		p.updatedAt = at.UTC()
	}
}

// RecordProgressLine parses one line from `ffmpeg -progress pipe:1`.
func (t *PlaybackTracker) RecordProgressLine(path, line string, at time.Time) {
	if t == nil {
		return
	}
	key, val, ok := strings.Cut(strings.TrimSpace(line), "=")
	if !ok {
		return
	}
	if key != "out_time_us" && key != "out_time_ms" {
		return
	}
	us, err := strconv.ParseInt(strings.TrimSpace(val), 10, 64)
	if err != nil || us < 0 {
		return
	}

	t.mu.Lock()
	defer t.mu.Unlock()
	p, exists := t.profiles[path]
	if !exists {
		return
	}
	if p.startedAt.IsZero() {
		p.startedAt = at.UTC()
	}
	p.outTimeUs = us
	p.updatedAt = at.UTC()
}

// Snapshot returns an atomic view of every profile's current playback state.
func (t *PlaybackTracker) Snapshot(now time.Time) PlaybackStateSnapshot {
	nowUTC := now.UTC()
	snap := PlaybackStateSnapshot{
		Service:   "onvif-replayer",
		NowUnixUs: nowUTC.UnixMicro(),
		Profiles:  make([]ProfilePlaybackState, 0),
	}
	if t == nil {
		return snap
	}

	t.mu.RLock()
	defer t.mu.RUnlock()
	for _, path := range t.order {
		p := t.profiles[path]
		if p == nil {
			continue
		}
		// Extrapolate smoothly from the last ffmpeg progress sample (emitted ~every 500ms)
		// capped at 2s so stale/stopped publishers do not drift forward indefinitely.
		outUs := p.outTimeUs
		if !p.updatedAt.IsZero() {
			deltaUs := nowUTC.Sub(p.updatedAt).Microseconds()
			if deltaUs > 0 && deltaUs <= 2_000_000 {
				outUs += deltaUs
			}
		}
		posUs := outUs
		var loopIdx int64
		if p.clipDurationUs > 0 {
			loopIdx = outUs / p.clipDurationUs
			posUs = outUs % p.clipDurationUs
		}
		item := ProfilePlaybackState{
			Token:          p.token,
			Path:           p.path,
			ClipDurationUs: p.clipDurationUs,
			OutTimeUs:      outUs,
			ClipPositionUs: posUs,
			LoopIndex:      loopIdx,
		}
		if !p.startedAt.IsZero() {
			item.StartedAt = p.startedAt.Format(time.RFC3339Nano)
		}
		if !p.updatedAt.IsZero() {
			item.UpdatedAt = p.updatedAt.Format(time.RFC3339Nano)
		}
		snap.Profiles = append(snap.Profiles, item)
	}
	return snap
}

var errMP4DurationNotFound = errors.New("mp4 mvhd duration not found")

// ProbeMP4Duration reads the movie header (moov/mvhd) duration from an MP4 file
// without spawning an external binary.
func ProbeMP4Duration(path string) (time.Duration, error) {
	f, err := os.Open(filepath.Clean(path)) //nolint:gosec // Operator-configured clip path.
	if err != nil {
		return 0, err
	}
	defer func() { _ = f.Close() }()

	st, err := f.Stat()
	if err != nil {
		return 0, err
	}
	return parseMP4Duration(f, 0, st.Size())
}

func parseMP4Duration(r io.ReaderAt, offset, end int64) (time.Duration, error) {
	var hdr [16]byte
	for pos := offset; pos+8 <= end; {
		if _, err := r.ReadAt(hdr[:8], pos); err != nil {
			return 0, err
		}
		size := int64(binary.BigEndian.Uint32(hdr[0:4]))
		boxType := string(hdr[4:8])
		headerLen := int64(8)

		switch size {
		case 0:
			size = end - pos
		case 1:
			if pos+16 > end {
				return 0, errMP4DurationNotFound
			}
			if _, err := r.ReadAt(hdr[8:16], pos+8); err != nil {
				return 0, err
			}
			rawSize := binary.BigEndian.Uint64(hdr[8:16])
			if rawSize > math.MaxInt64 {
				return 0, errMP4DurationNotFound
			}
			size = int64(rawSize)
			headerLen = 16
		}
		if size < headerLen || pos+size > end {
			return 0, errMP4DurationNotFound
		}

		bodyStart := pos + headerLen
		bodyEnd := pos + size
		switch boxType {
		case "moov":
			return parseMP4Duration(r, bodyStart, bodyEnd)
		case "mvhd":
			return parseMVHDBox(r, bodyStart, bodyEnd)
		}
		pos = bodyEnd
	}
	return 0, errMP4DurationNotFound
}

func parseMVHDBox(r io.ReaderAt, start, end int64) (time.Duration, error) {
	var buf [32]byte
	if end-start < 20 {
		return 0, errMP4DurationNotFound
	}
	n := min(int64(len(buf)), end-start)
	if _, err := r.ReadAt(buf[:n], start); err != nil {
		return 0, err
	}
	version := buf[0]
	var timescale uint32
	var duration uint64
	switch version {
	case 0:
		if n < 20 {
			return 0, errMP4DurationNotFound
		}
		timescale = binary.BigEndian.Uint32(buf[12:16])
		duration = uint64(binary.BigEndian.Uint32(buf[16:20]))
	case 1:
		if n < 32 {
			return 0, errMP4DurationNotFound
		}
		timescale = binary.BigEndian.Uint32(buf[20:24])
		duration = binary.BigEndian.Uint64(buf[24:32])
	default:
		return 0, errMP4DurationNotFound
	}
	if timescale == 0 {
		return 0, errMP4DurationNotFound
	}
	// Convert duration/timescale seconds into nanoseconds safely.
	secs := duration / uint64(timescale)
	rem := duration % uint64(timescale)
	if secs > math.MaxInt64/uint64(time.Second) {
		return 0, errMP4DurationNotFound
	}
	ns := secs*uint64(time.Second) + (rem*uint64(time.Second))/uint64(timescale)
	if ns > math.MaxInt64 {
		return 0, errMP4DurationNotFound
	}
	return time.Duration(ns), nil
}
