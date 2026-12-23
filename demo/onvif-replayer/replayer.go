package onvifreplayer

import (
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"text/template"
	"time"

	"github.com/carverauto/serviceradar/demo/mqttemitter"
)

//go:embed mediamtx.yml
var mediamtxTemplate string

type mediamtxData struct {
	RTSPPort    int
	PublishPass string
}

// Run supervises the ONVIF HTTP/SOAP facade, MediaMTX RTSP server, and one
// ffmpeg publisher per configured profile.
func Run(ctx context.Context, cfg Config, stdout, stderr io.Writer) int {
	logger := log.New(stdout, "onvif-replayer: ", log.LstdFlags)

	configPath, publishURL, err := prepareMediaMTX(cfg.ClipsDir, cfg.RTSPPort)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "onvif-replayer: prepare mediamtx: %v\n", err)
		return 1
	}
	defer func() { _ = os.Remove(configPath) }()

	runCtx, stopAll := context.WithCancel(ctx)
	defer stopAll()

	tracker := NewPlaybackTracker(cfg.Profiles)

	srv := &http.Server{
		Addr:              cfg.HTTPAddr,
		Handler:           NewHandlerWithTracker(cfg, tracker),
		ReadHeaderTimeout: 10 * time.Second,
	}
	httpErr := make(chan error, 1)
	go func() {
		logger.Printf("serving ONVIF SOAP on %s (profiles=%d)", cfg.HTTPAddr, len(cfg.Profiles))
		err := srv.ListenAndServe()
		if errors.Is(err, http.ErrServerClosed) {
			httpErr <- nil
			return
		}
		httpErr <- err
	}()
	defer func() {
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdownCtx)
	}()

	mediamtx := Child{Name: "mediamtx", Bin: cfg.MediamtxBin, Args: []string{configPath}}
	mediamtxErr := make(chan error, 1)
	go func() {
		mediamtxErr <- Supervise(runCtx, logger, []Child{mediamtx})
	}()

	rtspAddr := net.JoinHostPort("127.0.0.1", strconv.Itoa(cfg.RTSPPort))
	if err := WaitTCP(runCtx, rtspAddr, 45*time.Second); err != nil {
		stopAll()
		<-mediamtxErr
		_, _ = fmt.Fprintf(stderr, "onvif-replayer: mediamtx not ready: %v\n", err)
		return 1
	}
	logger.Printf("mediamtx ready on %s, starting %d publishers", rtspAddr, len(cfg.Profiles))

	publishers := make([]Child, 0, len(cfg.Profiles))
	for i, prof := range cfg.Profiles {
		profilePath := prof.Path
		publishers = append(publishers, Child{
			Name:       "ffmpeg/" + profilePath,
			Bin:        cfg.FFmpegBin,
			Args:       FFmpegArgs(prof, publishURL.String()),
			StartAfter: time.Duration(i) * time.Second,
			OnStart: func() {
				tracker.MarkStarted(profilePath, time.Now())
			},
			OnStdoutLine: func(line string) {
				tracker.RecordProgressLine(profilePath, line, time.Now())
			},
		})
	}

	ffmpegErr := make(chan error, 1)
	go func() {
		ffmpegErr <- Supervise(runCtx, logger, publishers)
	}()

	mqttDone := make(chan struct{})
	go func() {
		defer close(mqttDone)
		mqttemitter.Run(runCtx, cfg.MQTT, logger)
	}()

	select {
	case err := <-httpErr:
		stopAll()
		<-mediamtxErr
		<-ffmpegErr
		<-mqttDone
		return exitFor(err, ctx, stderr)
	case err := <-mediamtxErr:
		stopAll()
		<-ffmpegErr
		<-mqttDone
		return exitFor(err, ctx, stderr)
	case err := <-ffmpegErr:
		stopAll()
		<-mediamtxErr
		<-mqttDone
		return exitFor(err, ctx, stderr)
	case <-ctx.Done():
		stopAll()
		<-mediamtxErr
		<-ffmpegErr
		<-mqttDone
		return 0
	}
}

func prepareMediaMTX(clipsDir string, rtspPort int) (string, *url.URL, error) {
	var secret [32]byte
	if _, err := rand.Read(secret[:]); err != nil {
		return "", nil, err
	}
	password := hex.EncodeToString(secret[:])
	host := net.JoinHostPort("127.0.0.1", strconv.Itoa(rtspPort))
	u := &url.URL{Scheme: "rtsp", Host: host, User: url.UserPassword("replayer", password)}

	tmpl, err := template.New("mediamtx").Parse(mediamtxTemplate)
	if err != nil {
		return "", nil, err
	}
	dir := filepath.Dir(filepath.Clean(clipsDir))
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return "", nil, err
	}
	f, err := os.CreateTemp(dir, "mediamtx-*.yml")
	if err != nil {
		return "", nil, err
	}
	err = tmpl.Execute(f, mediamtxData{RTSPPort: rtspPort, PublishPass: password})
	closeErr := f.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		_ = os.Remove(f.Name())
		return "", nil, err
	}
	return f.Name(), u, nil
}

func exitFor(err error, ctx context.Context, stderr io.Writer) int {
	if ctx.Err() != nil || err == nil {
		return 0
	}
	_, _ = fmt.Fprintf(stderr, "onvif-replayer: %v\n", err)
	return 1
}
