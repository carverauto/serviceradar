// Command turnbench measures how many viewers one TURN relay carries.
//
// It plays both ends of every viewer: a browser that holds a TURN allocation,
// and a media pod that sends synthetic packets to the allocation's relay
// address. Both ends share one clock, so it measures one-way delay. It prints
// one JSON line per step and stops when loss exceeds -max-loss.
//
// The load is synthetic: 30 frames a second, a 600-packet keyframe each second
// and 10 packets for other frames, 1000 bytes per packet.
//
// go/tools/turnbench/bench.yaml holds the pods of one run. Rate a relay at the
// last step with at most 0.1% loss, over three runs, and leave out steps in
// which loader_drops is not zero or the node was busy.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/netip"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"time"
)

var (
	errSteps      = errors.New("-steps must be rising viewer counts")
	errMediaPorts = errors.New("-media-ports must be min-max")
	errLoadShape  = errors.New("packet counts, frame rate, group and payload size must be positive")
)

type options struct {
	server, front    string
	statusURL        string
	secret, label    string
	steps            []int
	duration, settle time.Duration
	keyframe, frame  int
	fps, size, group int
	pace             bool
	maxLoss          float64
	media            netip.Addr
	portMin, portMax uint16
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	err := run(ctx, os.Args[1:])

	stop()

	if err != nil {
		fmt.Fprintln(os.Stderr, "turnbench:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string) error {
	opts, err := parse(args)
	if err != nil {
		return err
	}

	bench := newBench(opts)
	defer bench.close()

	out := json.NewEncoder(os.Stdout)

	for _, viewers := range opts.steps {
		result, err := bench.step(ctx, viewers)
		if err != nil {
			return fmt.Errorf("%d viewers: %w", viewers, err)
		}

		if err := out.Encode(result); err != nil {
			return err
		}

		if result.LossPercent > opts.maxLoss {
			return nil
		}
	}

	return nil
}

func parse(args []string) (options, error) {
	var (
		opts                           options
		steps, ports, media, secretEnv string
	)

	flags := flag.NewFlagSet("turnbench", flag.ContinueOnError)
	flags.StringVar(&opts.server, "server", "", "relay ip:port")
	flags.StringVar(&opts.front, "front", "", "address the browsers dial if it is not -server, such as a proxy")
	flags.StringVar(&opts.statusURL, "status", "", "relay status URL, http://ip:9478/status")
	flags.StringVar(&secretEnv, "secret-env", "TURN_SECRET", "environment variable with the TURN REST secret")
	flags.StringVar(&opts.label, "label", "", "label copied to the output")
	flags.StringVar(&steps, "steps", "5,10,20,30,40,50,60,70,80,100,120", "viewer counts")
	flags.DurationVar(&opts.duration, "duration", 8*time.Second, "measured time per step")
	flags.DurationVar(&opts.settle, "settle", 3*time.Second, "time before each measurement")
	flags.IntVar(&opts.keyframe, "keyframe", 600, "packets per keyframe")
	flags.IntVar(&opts.frame, "frame", 10, "packets per other frame")
	flags.IntVar(&opts.fps, "fps", 30, "frames per second")
	flags.IntVar(&opts.size, "size", 1000, "payload bytes")
	flags.IntVar(&opts.group, "group", 1, "viewers per camera, which get their keyframes in the same instant")
	flags.BoolVar(&opts.pace, "pace", false, "spread keyframes like the media server's pacer")
	flags.Float64Var(&opts.maxLoss, "max-loss", 0.5, "stop after a step that loses more percent")
	flags.StringVar(&media, "media", "", "address the media packets come from; the relay must resolve it")
	flags.StringVar(&ports, "media-ports", "50000-50999", "media port range the relay is configured with")

	if err := flags.Parse(args); err != nil {
		return options{}, err
	}

	if opts.front == "" {
		opts.front = opts.server
	}

	if opts.keyframe < 1 || opts.frame < 1 || opts.fps < 1 || opts.group < 1 || opts.size < headerBytes {
		return options{}, errLoadShape
	}

	opts.secret = os.Getenv(secretEnv)

	var err error
	if opts.media, err = netip.ParseAddr(media); err != nil {
		return options{}, fmt.Errorf("-media: %w", err)
	}

	if opts.steps, err = parseSteps(steps); err != nil {
		return options{}, err
	}

	if _, err := fmt.Sscanf(ports, "%d-%d", &opts.portMin, &opts.portMax); err != nil || opts.portMin > opts.portMax {
		return options{}, errMediaPorts
	}

	return opts, nil
}

func parseSteps(list string) ([]int, error) {
	var steps []int

	for field := range strings.SplitSeq(list, ",") {
		viewers, err := strconv.Atoi(field)
		if err != nil || viewers < 1 || (len(steps) > 0 && viewers <= steps[len(steps)-1]) {
			return nil, errSteps
		}

		steps = append(steps, viewers)
	}

	return steps, nil
}
