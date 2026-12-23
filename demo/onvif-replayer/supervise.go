package onvifreplayer

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"strconv"
	"sync"
	"time"
)

var errSupervise = errors.New("supervise")

// Child is one supervised child process (MediaMTX or an ffmpeg publisher).
type Child struct {
	Name         string
	Bin          string
	Args         []string
	StartAfter   time.Duration
	OnStart      func()
	OnStdoutLine func(line string)
}

// FFmpegArgs builds ffmpeg arguments for one profile: when ClipPath is set and
// exists on disk, loop that clip cleanly; otherwise synthesize a live H.264
// no-B-frame test pattern stream matching the profile resolution and framerate.
func FFmpegArgs(profile ProfileSpec, rtspBase string) []string {
	target := rtspBase + "/" + profile.Path
	if profile.ClipPath != "" {
		if _, err := os.Stat(profile.ClipPath); err == nil {
			return []string{
				"-hide_banner", "-loglevel", "warning",
				"-nostats", "-progress", "pipe:1",
				"-re",
				"-stream_loop", "-1",
				"-i", profile.ClipPath,
				"-c", "copy",
				"-f", "rtsp",
				"-rtsp_transport", "tcp",
				target,
			}
		}
	}

	gop := max(profile.Framerate*2, 30)
	return []string{
		"-hide_banner", "-loglevel", "warning",
		"-nostats", "-progress", "pipe:1",
		"-re",
		"-f", "lavfi",
		"-i", fmt.Sprintf("testsrc2=size=%dx%d:rate=%d", profile.Width, profile.Height, profile.Framerate),
		"-c:v", "libx264",
		"-preset", "ultrafast",
		"-tune", "zerolatency",
		"-bf", "0",
		"-g", strconv.Itoa(gop),
		"-pix_fmt", "yuv420p",
		"-b:v", fmt.Sprintf("%dk", profile.Bitrate),
		"-an",
		"-f", "rtsp",
		"-rtsp_transport", "tcp",
		target,
	}
}

type childLogWriter struct {
	mu      sync.Mutex
	log     *log.Logger
	name    string
	onLine  func(string)
	pending []byte
}

func (w *childLogWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.pending = append(w.pending, p...)
	for {
		i := bytes.IndexByte(w.pending, '\n')
		if i < 0 {
			break
		}
		line := string(w.pending[:i])
		if w.onLine != nil {
			w.onLine(line)
		} else {
			w.log.Printf("[%s] %s", w.name, line)
		}
		w.pending = w.pending[i+1:]
	}
	return len(p), nil
}

func (w *childLogWriter) Flush() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if len(w.pending) > 0 {
		line := string(w.pending)
		if w.onLine != nil {
			w.onLine(line)
		} else {
			w.log.Printf("[%s] %s", w.name, line)
		}
		w.pending = nil
	}
}

// Supervise starts each child and cancels all siblings when the first exits.
func Supervise(ctx context.Context, logger *log.Logger, children []Child) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	var wg sync.WaitGroup
	errs := make(chan error, len(children))

	for _, child := range children {
		cmd := exec.CommandContext(ctx, child.Bin, child.Args...)
		stderrOut := &childLogWriter{log: logger, name: child.Name}
		var stdoutOut *childLogWriter
		if child.OnStdoutLine != nil {
			stdoutOut = &childLogWriter{log: logger, name: child.Name, onLine: child.OnStdoutLine}
			cmd.Stdout = stdoutOut
			cmd.Stderr = stderrOut
		} else {
			cmd.Stdout, cmd.Stderr = stderrOut, stderrOut
		}
		wg.Add(1)
		go func(c Child, command *exec.Cmd, outErr, outStd *childLogWriter) {
			defer wg.Done()
			if c.StartAfter > 0 {
				timer := time.NewTimer(c.StartAfter)
				defer timer.Stop()
				select {
				case <-timer.C:
				case <-ctx.Done():
					return
				}
			}
			if err := command.Start(); err != nil {
				errs <- fmt.Errorf("%s start: %w", c.Name, err)
				return
			}
			if c.OnStart != nil {
				c.OnStart()
			}
			logger.Printf("started %s (pid %d)", c.Name, command.Process.Pid)
			err := command.Wait()
			outErr.Flush()
			if outStd != nil {
				outStd.Flush()
			}
			select {
			case errs <- fmt.Errorf("%s exited: %w", c.Name, err):
			case <-ctx.Done():
			}
		}(child, cmd, stderrOut, stdoutOut)
	}

	select {
	case first := <-errs:
		cancel()
		wg.Wait()
		return first
	case <-ctx.Done():
		cancel()
		wg.Wait()
		return ctx.Err()
	}
}

// WaitTCP polls until addr accepts TCP or timeout elapses.
func WaitTCP(ctx context.Context, addr string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	lastErr := context.DeadlineExceeded
	for time.Now().Before(deadline) {
		conn, err := (&net.Dialer{Timeout: 2 * time.Second}).DialContext(ctx, "tcp", addr)
		if err == nil {
			_ = conn.Close()
			return nil
		}
		lastErr = err
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(500 * time.Millisecond):
		}
	}
	return fmt.Errorf("%w: wait for %s: %w", errSupervise, addr, lastErr)
}
