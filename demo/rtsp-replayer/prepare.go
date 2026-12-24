package replayer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

var errPrepare = errors.New("prepare clip")

// Rendition names one encoding of a clip, as a camera names its streams.
type Rendition string

// The two streams a typical IP camera offers.
const (
	RenditionMain Rendition = "main"
	RenditionSub  Rendition = "sub"
)

// renditions is the encode order; it also decides ffmpeg's output order.
var renditions = []Rendition{RenditionMain, RenditionSub}

// encodeArgs holds the video settings for each rendition. The scale filters
// only shrink and keep the aspect ratio. Rates and tight VBV buffers match a
// Constrained Baseline IP camera so IDR keyframes stay compact (~30-60 KB)
// rather than blasting multi-hundred-KB UDP/TURN bursts every 2 seconds.
var encodeArgs = map[Rendition][]string{
	RenditionMain: h264Args("min(1920,iw)", "min(1080,ih)", "2000k", "400k"),
	RenditionSub:  h264Args("min(640,iw)", "min(360,ih)", "600k", "150k"),
}

// h264Args encodes Constrained Baseline without B-frames (the agent relay
// needs that), zerolatency tuning, tight VBV/ipratio to cap keyframe bursts,
// and a keyframe every 60 frames (2 s for ~30 fps clips). Threads are capped
// because x264 otherwise sizes itself to the node, not to the container's CPU
// and memory limits.
func h264Args(width, height, rate, buffer string) []string {
	return []string{
		"-map", "0:v:0",
		"-vf", fmt.Sprintf("scale=w='%s':h='%s':force_original_aspect_ratio=decrease:force_divisible_by=2", width, height),
		"-c:v", "libx264",
		"-profile:v", "baseline",
		"-preset", "veryfast",
		"-tune", "zerolatency",
		"-threads", "2",
		"-b:v", rate, "-maxrate", rate, "-bufsize", buffer,
		"-x264-params", "ipratio=1.1",
		"-bf", "0",
		"-g", "60", "-keyint_min", "60", "-sc_threshold", "0",
		"-pix_fmt", "yuv420p",
		"-an",
		"-f", "mp4",
	}
}

// preparer encodes clips into dir.
type preparer struct {
	ffmpeg   string
	clipsDir string
	dir      string
	log      *log.Logger
}

// file is where a finished rendition lives. The name covers the source digest
// and the encode settings, so a change to either never finds an old file.
func (p *preparer) file(clip Clip, r Rendition) string {
	sum := sha256.Sum256([]byte(clip.SHA256 + "\x00" + strings.Join(encodeArgs[r], "\x00")))
	return filepath.Join(p.dir, fmt.Sprintf("%s-%s-%s.mp4", clip.Name, r, hex.EncodeToString(sum[:8])))
}

// prepared reports whether every rendition of clip exists. A file only gets
// its final name once ffmpeg has succeeded, so an existing file is a complete
// one.
func (p *preparer) prepared(clip Clip) (bool, error) {
	for _, r := range renditions {
		if _, err := os.Stat(p.file(clip, r)); errors.Is(err, os.ErrNotExist) {
			return false, nil
		} else if err != nil {
			return false, fmt.Errorf("%w %s: %w", errPrepare, clip.Name, err)
		}
	}
	return true, nil
}

// prepare makes every rendition of clip available, encoding it unless it is
// already prepared.
func (p *preparer) prepare(ctx context.Context, clip Clip) error {
	if ready, err := p.prepared(clip); err != nil || ready {
		if ready {
			p.log.Printf("clip %s already prepared, keeping", clip.Name)
		}
		return err
	}

	if err := os.MkdirAll(p.dir, 0o755); err != nil {
		return fmt.Errorf("%w %s: %w", errPrepare, clip.Name, err)
	}
	args := []string{
		"-hide_banner", "-loglevel", "warning", "-y",
		"-threads", "2",
		"-i", filepath.Join(p.clipsDir, filepath.Base(clip.Key)),
	}
	for _, r := range renditions {
		args = append(args, encodeArgs[r]...)
		args = append(args, p.file(clip, r)+".tmp")
	}
	p.log.Printf("clip %s encoding", clip.Name)
	start := time.Now()
	err := Supervise(ctx, p.log, []Child{{Name: "encode/" + clip.Name, Bin: p.ffmpeg, Args: args}})
	var exit *ExitError
	if !errors.As(err, &exit) || exit.Err != nil {
		return fmt.Errorf("%w %s: %w", errPrepare, clip.Name, err)
	}
	for _, r := range renditions {
		final := p.file(clip, r)
		if err := install(final+".tmp", final); err != nil {
			return fmt.Errorf("%w %s: %w", errPrepare, clip.Name, err)
		}
	}
	p.log.Printf("clip %s prepared in %s", clip.Name, time.Since(start).Round(time.Second))
	return nil
}

// install flushes tmp to disk before naming it final, so that a node crash
// cannot leave a short file under a name that means complete.
func install(tmp, final string) error {
	f, err := os.OpenFile(tmp, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	if err := errors.Join(f.Sync(), f.Close()); err != nil {
		return err
	}
	return os.Rename(tmp, final)
}

// publish starts the publishers of each prepared clip at once and encodes the
// others one after another, starting each clip's publishers as soon as its own
// encode finishes. The renditions of a clip become ready together, so paths
// with equal offsets show the same moment. It returns when an encode fails or
// a publisher exits, after stopping the rest; no encode starts after a failed
// one.
func (p *preparer) publish(ctx context.Context, lock *Lock, paths *Paths, rtspBase string) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	var wg sync.WaitGroup
	errs := make(chan error, len(lock.Clips)+1)
	start := func(publishers []Child) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			errs <- Supervise(ctx, p.log, publishers)
		}()
	}
	type pendingClip struct {
		clip       Clip
		publishers []Child
	}
	var pending []pendingClip
	for _, clip := range lock.Clips {
		var publishers []Child
		for _, path := range paths.Paths {
			if path.Clip != clip.Name {
				continue
			}
			publishers = append(publishers, Child{
				Name:       "ffmpeg/" + path.Path,
				Bin:        p.ffmpeg,
				Args:       FFmpegArgs(p.file(clip, path.Rendition), rtspBase, path.Path),
				StartAfter: time.Duration(path.StartOffsetSeconds * float64(time.Second)),
			})
		}
		if len(publishers) == 0 {
			continue
		}
		if ready, err := p.prepared(clip); err == nil && ready {
			p.log.Printf("clip %s already prepared, keeping", clip.Name)
			start(publishers)
		} else {
			pending = append(pending, pendingClip{clip: clip, publishers: publishers})
		}
	}

	wg.Add(1)
	go func() {
		defer wg.Done()
		for _, c := range pending {
			if err := p.prepare(ctx, c.clip); err != nil {
				errs <- err
				return
			}
			start(c.publishers)
		}
	}()

	err := <-errs
	cancel()
	wg.Wait()
	return err
}
