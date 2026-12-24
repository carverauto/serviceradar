//go:build uplink_prototype

// Command camera-uplink-bench runs the parts of the phase 0 stop gate of
// openspec/changes/scale-camera-media-uplink. README.md has the runs.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"github.com/carverauto/serviceradar/go/pkg/lifecycle"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/synth"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/verdict"
)

const (
	exitFailed       = 1
	exitMiddle       = 2
	exitStop         = 3
	exitInconclusive = 4
)

var (
	errUsage        = errors.New("usage: camera-uplink-bench pki|fetch|generate|agent|rtsp|rtsp-read|sink|measure [flags]")
	errVerdict      = errors.New("the run did not pass")
	errInconclusive = errors.New("the run could not be completed")
)

type verdictError struct{ verdict verdict.Verdict }

func (e verdictError) Error() string { return fmt.Sprintf("%s: %s", errVerdict, e.verdict) }
func (verdictError) Unwrap() error   { return errVerdict }

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	err := run(ctx, os.Args[1:])
	stop()
	if err != nil {
		_, _ = fmt.Fprintln(os.Stderr, "camera-uplink-bench:", err)
		os.Exit(exitCode(err))
	}
}

func exitCode(err error) int {
	var judged verdictError
	if errors.Is(err, errInconclusive) {
		return exitInconclusive
	}
	if !errors.As(err, &judged) {
		return exitFailed
	}
	switch judged.verdict {
	case verdict.Middle:
		return exitMiddle
	case verdict.Stop:
		return exitStop
	case verdict.Pass, verdict.NotJudged, verdict.Inconclusive:
	}
	return exitInconclusive
}

func run(ctx context.Context, args []string) error {
	if len(args) == 0 {
		return errUsage
	}
	flags := flag.NewFlagSet(args[0], flag.ContinueOnError)
	commands := map[string]func(context.Context, *flag.FlagSet, []string) error{
		"pki":       runPKI,
		"fetch":     runFetch,
		"generate":  runGenerate,
		"agent":     runAgent,
		"rtsp":      runRTSP,
		"rtsp-read": runRTSPRead,
		"sink":      runSink,
		"measure":   runMeasure,
	}
	command, ok := commands[args[0]]
	if !ok {
		return errUsage
	}
	return command(ctx, flags, args[1:])
}

func planFlags(flags *flag.FlagSet) *synth.Plan {
	plan := &synth.Plan{}
	flags.IntVar(&plan.Cameras, "cameras", 0, "number of cameras")
	flags.StringVar((*string)(&plan.Profile), "profile", string(synth.ProfileUniform), "uniform, mixed or aligned")
	flags.IntVar(&plan.BlockedEvery, "blocked-every", 0, "let core hang on every nth camera")
	return plan
}

func ready(component string) func() {
	return func() { _, _ = fmt.Printf("uplink-bench %s ready\n", component) }
}

func newLogger(ctx context.Context) (logger.Logger, error) {
	return lifecycle.CreateComponentLogger(ctx, "uplink-bench", &logger.Config{Level: "warn", Output: "stderr"})
}

// serveStats runs work beside the component's stats server and ends with whichever
// ends first.
func serveStats(ctx context.Context, component, address string, work func(context.Context, *meter.Meter, <-chan struct{}) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	m := meter.New()
	server := meter.NewServer(component, address, m)
	ended := make(chan error, 2)
	go func() { ended <- server.Run(ctx) }()
	go func() { ended <- work(ctx, m, server.Started()) }()
	first := <-ended
	cancel()
	return errors.Join(first, <-ended)
}

func printJSON(value any) error {
	encoder := json.NewEncoder(os.Stdout)
	encoder.SetIndent("", "  ")
	return encoder.Encode(value)
}
