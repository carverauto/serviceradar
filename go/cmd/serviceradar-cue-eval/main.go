package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"runtime/debug"
	"sync/atomic"
	"time"
)

const (
	defaultMaxEvals      = 500
	defaultMemLimitBytes = 256 * 1024 * 1024
	watchdogGrace        = 250 * time.Millisecond
)

var (
	errInvalidMaxPayloadBytes = errors.New("--max-payload-bytes is out of range")
	errInvalidMaxEvals        = errors.New("--max-evals must be >= 0")
)

type workerConfig struct {
	maxPayloadBytes uint32
	maxEvals        int64
}

type streamOptions struct {
	abortOnEOF         bool
	hardExitOnWatchdog bool
}

type frameReadResult struct {
	raw []byte
	err error
}

func parseFlags(args []string) (workerConfig, error) {
	fs := flag.NewFlagSet("serviceradar-cue-eval", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)

	maxPayload := fs.Uint64("max-payload-bytes", uint64(DefaultMaxPayloadBytes), "maximum single frame payload size in bytes")
	maxEvals := fs.Int64("max-evals", defaultMaxEvals, "maximum evaluations before clean worker self-recycling (0 disables)")

	if err := fs.Parse(args); err != nil {
		return workerConfig{}, err
	}
	if *maxPayload == 0 || *maxPayload > uint64(HardMaxPayloadBytes) {
		return workerConfig{}, fmt.Errorf("%w (must be between 1 and %d)", errInvalidMaxPayloadBytes, HardMaxPayloadBytes)
	}
	if *maxEvals < 0 {
		return workerConfig{}, errInvalidMaxEvals
	}

	return workerConfig{
		maxPayloadBytes: uint32(*maxPayload),
		maxEvals:        *maxEvals,
	}, nil
}

func configureMemoryLimit() {
	if os.Getenv("GOMEMLIMIT") == "" {
		debug.SetMemoryLimit(defaultMemLimitBytes)
	}
}

func shouldRecycle(evalCount int64, cfg workerConfig) bool {
	return cfg.maxEvals > 0 && evalCount >= cfg.maxEvals
}

func startFrameReader(r io.Reader, maxPayloadBytes uint32, inFlight *atomic.Bool, abortOnEOF bool) <-chan frameReadResult {
	ch := make(chan frameReadResult)
	go func() {
		defer close(ch)
		for {
			raw, err := readFrame(r, maxPayloadBytes)
			if err != nil {
				if abortOnEOF && errors.Is(err, io.EOF) && inFlight.Load() {
					os.Exit(0)
				}
				ch <- frameReadResult{err: err}
				if errors.Is(err, io.EOF) {
					return
				}
				if ce, ok := isCodedError(err); ok && !ce.fatal {
					continue
				}
				return
			}
			ch <- frameReadResult{raw: raw}
		}
	}()
	return ch
}

func serveStream(r io.Reader, w io.Writer, cfg workerConfig) int {
	return serveStreamWithOptions(r, w, cfg, streamOptions{})
}

func serveStreamWithOptions(r io.Reader, w io.Writer, cfg workerConfig, opts streamOptions) int {
	eval := newEvaluator()
	var inFlight atomic.Bool

	var frames <-chan frameReadResult
	if opts.abortOnEOF {
		frames = startFrameReader(r, cfg.maxPayloadBytes, &inFlight, true)
	}

	nextFrame := func() ([]byte, error) {
		if frames != nil {
			res, ok := <-frames
			if !ok {
				return nil, io.EOF
			}
			return res.raw, res.err
		}
		return readFrame(r, cfg.maxPayloadBytes)
	}

	for {
		raw, err := nextFrame()
		if err != nil {
			if errors.Is(err, io.EOF) {
				return 0
			}
			if ce, ok := isCodedError(err); ok {
				_ = writeFrame(w, errorResponse("", ce.code, ce.message, ce.details), cfg.maxPayloadBytes)
				if ce.fatal {
					return 1
				}
				continue
			}
			log.Printf("frame read error: %v", err)
			return 1
		}

		var req Request
		if uErr := json.Unmarshal(raw, &req); uErr != nil {
			_ = writeFrame(w, errorResponse("", ErrCodeInvalidRequest, fmt.Sprintf("invalid request JSON: %v", uErr), nil), cfg.maxPayloadBytes)
			continue
		}

		var watchdog *time.Timer
		if opts.hardExitOnWatchdog && req.Method != "health" {
			deadline := time.Duration(clampTimeoutMS(req.TimeoutMS))*time.Millisecond + watchdogGrace
			watchdog = time.AfterFunc(deadline, func() {
				os.Exit(1)
			})
		}

		inFlight.Store(true)
		start := time.Now()
		res, evalCount, evalErr := eval.handle(req)
		durationUS := time.Since(start).Microseconds()

		var resp Response
		fatalAfterReply := false
		if evalErr != nil {
			if ce, ok := isCodedError(evalErr); ok {
				resp = errorResponse(req.ID, ce.code, ce.message, ce.details)
				fatalAfterReply = ce.fatal
			} else {
				resp = errorResponse(req.ID, ErrCodeEvalError, evalErr.Error(), nil)
			}
			resp.Metrics = &Metrics{DurationUS: durationUS, EvalCount: evalCount}
		} else {
			resp = Response{
				ID:      req.ID,
				OK:      true,
				Result:  res,
				Metrics: &Metrics{DurationUS: durationUS, EvalCount: evalCount},
			}
		}

		wErr := writeFrame(w, resp, cfg.maxPayloadBytes)
		inFlight.Store(false)
		if watchdog != nil {
			watchdog.Stop()
		}
		if wErr != nil {
			log.Printf("frame write error: %v", wErr)
			return 1
		}
		if fatalAfterReply {
			return 1
		}
		if shouldRecycle(evalCount, cfg) {
			return 0
		}
	}
}

func main() {
	configureParentDeathSignal()
	log.SetOutput(os.Stderr)
	log.SetFlags(log.LstdFlags | log.LUTC)

	cfg, err := parseFlags(os.Args[1:])
	if err != nil {
		os.Exit(2)
	}
	configureMemoryLimit()
	os.Exit(serveStreamWithOptions(os.Stdin, os.Stdout, cfg, streamOptions{
		abortOnEOF:         true,
		hardExitOnWatchdog: true,
	}))
}
