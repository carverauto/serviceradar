package replayer

import (
	"archive/tar"
	"bufio"
	"bytes"
	"errors"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// imageFFmpeg unpacks the ffmpeg binary from the layer the image ships.
func imageFFmpeg(t *testing.T) string {
	t.Helper()
	if os.Getenv("FFMPEG_TAR") == "" {
		t.Skip("needs the image's ffmpeg layer; run //demo/rtsp-replayer:encode_test")
	}
	layer, err := os.Open(filepath.Join(os.Getenv("TEST_SRCDIR"), os.Getenv("TEST_WORKSPACE"), os.Getenv("FFMPEG_TAR")))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = layer.Close() }()
	for r := tar.NewReader(layer); ; {
		header, err := r.Next()
		if errors.Is(err, io.EOF) {
			t.Fatal("no ffmpeg in the image layer")
		}
		if err != nil {
			t.Fatal(err)
		}
		if filepath.Clean(header.Name) != "usr/local/bin/ffmpeg" {
			continue
		}
		raw, err := io.ReadAll(r)
		if err != nil {
			t.Fatal(err)
		}
		bin := filepath.Join(t.TempDir(), "ffmpeg")
		if err := os.WriteFile(bin, raw, 0o700); err != nil {
			t.Fatal(err)
		}
		return bin
	}
}

func ffmpegOutput(t *testing.T, bin string, args ...string) []byte {
	t.Helper()
	var stderr bytes.Buffer
	cmd := exec.CommandContext(t.Context(), bin, append([]string{"-hide_banner", "-loglevel", "error"}, args...)...)
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("ffmpeg: %v\n%s", err, stderr.String())
	}
	return out
}

// TestEncodeBehavesLikeACamera encodes detailed, noisy 1080p video, far above
// the target rate, with the ffmpeg in the image and inspects every packet.
func TestEncodeBehavesLikeACamera(t *testing.T) {
	const seconds = 6
	bin := imageFFmpeg(t)
	dir := t.TempDir()
	clip := Clip{Name: "noisy", Key: "noisy.mp4", SHA256: strings.Repeat("ab", 32)}
	source := filepath.Join(dir, clip.Key)
	ffmpegOutput(t, bin, "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration="+strconv.Itoa(seconds),
		"-vf", "noise=alls=12:allf=t", "-c:v", "libx264", "-preset", "ultrafast", "-threads", "2",
		"-b:v", "18M", "-pix_fmt", "yuv420p", source)

	p := &preparer{ffmpeg: bin, clipsDir: dir, dir: filepath.Join(dir, "prepared"), log: log.New(io.Discard, "", 0)}
	if err := p.prepare(t.Context(), clip); err != nil {
		t.Fatal(err)
	}

	for _, tc := range []struct {
		rendition   Rendition
		dimensions  string
		maxBitrate  int
		maxKeyframe int
	}{
		{RenditionMain, "1920x1080", 4_500_000, 300_000},
		{RenditionSub, "640x360", 800_000, 80_000},
	} {
		t.Run(string(tc.rendition), func(t *testing.T) {
			// framecrc lists stream, dts, pts, duration, size and checksum
			// per packet, plus a flags field on packets that are not keyframes.
			out := ffmpegOutput(t, bin, "-i", p.file(clip, tc.rendition), "-c", "copy", "-f", "framecrc", "-")
			if !strings.Contains(string(out), "#dimensions 0: "+tc.dimensions+"\n") {
				t.Errorf("dimensions are not %s", tc.dimensions)
			}
			total, frame := 0, 0
			for lines := bufio.NewScanner(bytes.NewReader(out)); lines.Scan(); {
				if strings.HasPrefix(lines.Text(), "#") {
					continue
				}
				fields := strings.Split(strings.ReplaceAll(lines.Text(), " ", ""), ",")
				if fields[1] != fields[2] {
					t.Fatalf("frame %d is reordered (dts %s, pts %s): B-frames", frame, fields[1], fields[2])
				}
				size, err := strconv.Atoi(fields[4])
				if err != nil {
					t.Fatal(err)
				}
				keyframe := !strings.Contains(lines.Text(), "F=")
				if want := frame%60 == 0; keyframe != want {
					t.Errorf("frame %d keyframe = %v, want %v", frame, keyframe, want)
				}
				if keyframe && size > tc.maxKeyframe {
					t.Errorf("frame %d: keyframe of %d bytes, limit %d", frame, size, tc.maxKeyframe)
				}
				total += size
				frame++
			}
			if frame != seconds*30 {
				t.Errorf("got %d frames, want %d", frame, seconds*30)
			}
			bitrate := total * 8 / seconds
			t.Logf("%s: %d bit/s", tc.rendition, bitrate)
			if bitrate > tc.maxBitrate {
				t.Errorf("bitrate %d, limit %d", bitrate, tc.maxBitrate)
			}
		})
	}
}
