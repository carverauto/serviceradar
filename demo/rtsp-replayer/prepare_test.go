package replayer

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
)

const fakeControlEnv = "REPLAYER_TEST_FFMPEG_CONTROL"

// TestMain lets this binary stand in for ffmpeg: tests that set
// fakeControlEnv point the preparer at os.Args[0].
func TestMain(m *testing.M) {
	if addr := os.Getenv(fakeControlEnv); addr != "" {
		os.Exit(fakeFFmpeg(addr, os.Args[1:]))
	}
	os.Exit(m.Run())
}

// fakeFFmpeg reports each invocation to the test and does nothing further
// until the test answers. An encode leaves partial output until it is told ok.
func fakeFFmpeg(addr string, args []string) int {
	conn, err := (&net.Dialer{}).DialContext(context.Background(), "tcp", addr)
	if err != nil {
		return 2
	}
	defer func() { _ = conn.Close() }()
	input := args[slices.Index(args, "-i")+1]
	if slices.Contains(args, "-stream_loop") {
		content, err := os.ReadFile(input)
		if err != nil {
			return 2
		}
		_, _ = fmt.Fprintf(conn, "publish %s %s %s\n", filepath.Base(args[len(args)-1]), filepath.Base(input), content)
		_, _ = io.Copy(io.Discard, conn)
		return 0
	}
	write := func(content string) bool {
		for _, arg := range args {
			if strings.HasSuffix(arg, ".tmp") && os.WriteFile(arg, []byte(content), 0o600) != nil {
				return false
			}
		}
		return true
	}
	if !write("partial") {
		return 2
	}
	_, _ = fmt.Fprintf(conn, "encode %s\n", filepath.Base(input))
	reply, _ := bufio.NewReader(conn).ReadString('\n')
	if reply != "ok\n" || !write("complete") {
		return 1
	}
	return 0
}

type fakeCall struct {
	line string
	conn net.Conn
}

func (c fakeCall) reply(t *testing.T, answer string) {
	t.Helper()
	if _, err := fmt.Fprintln(c.conn, answer); err != nil {
		t.Fatal(err)
	}
}

// fakePreparer returns a preparer whose ffmpeg is this binary, and the calls
// that ffmpeg makes.
func fakePreparer(t *testing.T) (*preparer, <-chan fakeCall) {
	t.Helper()
	ln, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	// Keep every connection referenced: an unreachable one is closed by the
	// garbage collector, and a fake publisher exits when its connection closes.
	var mu sync.Mutex
	var conns []net.Conn
	t.Cleanup(func() {
		_ = ln.Close()
		mu.Lock()
		defer mu.Unlock()
		for _, conn := range conns {
			_ = conn.Close()
		}
	})
	t.Setenv(fakeControlEnv, ln.Addr().String())
	calls := make(chan fakeCall)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			mu.Lock()
			conns = append(conns, conn)
			mu.Unlock()
			go func() {
				line, err := bufio.NewReader(conn).ReadString('\n')
				if err != nil {
					return
				}
				select {
				case calls <- fakeCall{line: strings.TrimSpace(line), conn: conn}:
				case <-t.Context().Done():
				}
			}()
		}
	}()
	dir := t.TempDir()
	return &preparer{
		ffmpeg:   os.Args[0],
		clipsDir: filepath.Join(dir, "clips"),
		dir:      filepath.Join(dir, "prepared"),
		log:      testLogger(),
	}, calls
}

// nextCall waits for ffmpeg to be run, or fails if the work ended instead.
func nextCall(t *testing.T, calls <-chan fakeCall, done <-chan error) fakeCall {
	t.Helper()
	select {
	case call := <-calls:
		return call
	case err := <-done:
		t.Fatalf("finished without running ffmpeg: %v", err)
		return fakeCall{}
	}
}

func fakeClip(name, digest string) Clip {
	return Clip{Name: name, Key: name + ".mp4", SHA256: strings.Repeat(digest, 32)}
}

func TestPrepareReusesOnlyCompleteFiles(t *testing.T) {
	p, calls := fakePreparer(t)
	prepare := func(clip Clip) <-chan error {
		done := make(chan error, 1)
		go func() { done <- p.prepare(t.Context(), clip) }()
		return done
	}
	clip := fakeClip("yard", "ab")

	done := prepare(clip)
	nextCall(t, calls, done).reply(t, "fail")
	if err := <-done; err == nil {
		t.Fatal("a failed encode was accepted")
	}

	// The failed encode left partial output behind; it must not be reused.
	done = prepare(clip)
	nextCall(t, calls, done).reply(t, "ok")
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	for _, r := range renditions {
		if got, err := os.ReadFile(p.file(clip, r)); err != nil || string(got) != "complete" {
			t.Fatalf("%s rendition = %q, %v", r, got, err)
		}
	}

	select {
	case err := <-prepare(clip):
		if err != nil {
			t.Fatal(err)
		}
	case call := <-calls:
		t.Fatalf("complete files were not reused: %s", call.line)
	}

	// The same clip name with new content is a different source.
	done = prepare(fakeClip("yard", "cd"))
	nextCall(t, calls, done).reply(t, "ok")
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestPublishStartsReadyClipWhileAnotherEncodes(t *testing.T) {
	p, calls := fakePreparer(t)
	lock := &Lock{Clips: []Clip{fakeClip("yard", "ab"), fakeClip("road", "cd")}}
	paths := &Paths{Paths: []RTSPPath{
		{Path: "yard-main", Clip: "yard", Rendition: RenditionMain},
		{Path: "yard-sub", Clip: "yard", Rendition: RenditionSub},
		{Path: "road-main", Clip: "road", Rendition: RenditionMain},
		{Path: "road-sub", Clip: "road", Rendition: RenditionSub},
	}}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- p.publish(ctx, lock, paths, "rtsp://127.0.0.1:1") }()

	published := func(clip Clip) []string {
		var lines []string
		for _, r := range renditions {
			lines = append(lines, fmt.Sprintf("publish %s-%s %s complete", clip.Name, r, filepath.Base(p.file(clip, r))))
		}
		return lines
	}

	// Clips are encoded one at a time, in lock order.
	encode := nextCall(t, calls, done)
	first, second := lock.Clips[0], lock.Clips[1]
	if want := "encode " + first.Key; encode.line != want {
		t.Fatalf("first ffmpeg call = %q, want %q", encode.line, want)
	}
	encode.reply(t, "ok")

	// The first clip goes on air while the second one's encode is unanswered.
	var got []string
	for range len(renditions) + 1 {
		call := nextCall(t, calls, done)
		if strings.HasPrefix(call.line, "encode ") {
			encode = call
		}
		got = append(got, call.line)
	}
	want := append(published(first), "encode "+second.Key)
	slices.Sort(got)
	slices.Sort(want)
	if !slices.Equal(got, want) {
		t.Fatalf("while the second clip encodes, ffmpeg calls = %q, want %q", got, want)
	}

	encode.reply(t, "ok")
	got = nil
	for range renditions {
		got = append(got, nextCall(t, calls, done).line)
	}
	slices.Sort(got)
	if want := published(second); !slices.Equal(got, want) {
		t.Fatalf("after the second encode, ffmpeg calls = %q, want %q", got, want)
	}

	cancel()
	<-done
}

func TestPublishFailsWhenAnEncodeFails(t *testing.T) {
	p, calls := fakePreparer(t)
	yard, road := fakeClip("yard", "ab"), fakeClip("road", "cd")
	paths := &Paths{Paths: []RTSPPath{
		{Path: "yard-main", Clip: "yard", Rendition: RenditionMain},
		{Path: "road-main", Clip: "road", Rendition: RenditionMain},
	}}
	done := make(chan error, 1)
	go func() { done <- p.publish(t.Context(), &Lock{Clips: []Clip{yard, road}}, paths, "rtsp://127.0.0.1:1") }()
	encode := nextCall(t, calls, done)
	if want := "encode " + yard.Key; encode.line != want {
		t.Fatalf("first ffmpeg call = %q, want %q", encode.line, want)
	}
	encode.reply(t, "fail")
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "yard") {
			t.Fatalf("error = %v, want one naming the clip", err)
		}
	case call := <-calls:
		t.Fatalf("ran ffmpeg after a failed encode: %s", call.line)
	}

	// The fake encoder writes its output before reporting in, and publish has
	// waited for every child, so any started encode of road left a file.
	entries, err := os.ReadDir(p.dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), road.Name+"-") {
			t.Fatalf("road was encoded after yard failed: %s", entry.Name())
		}
	}
}
