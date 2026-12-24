//go:build uplink_prototype

package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/measure"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/pki"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/rtspsim"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/uplink"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/verdict"
)

const (
	defaultStats   = ":9100"
	defaultWarmup  = time.Minute
	defaultWindow  = 30 * time.Minute
	defaultSettle  = 30 * time.Second
	defaultStreams = 64
	startupTimeout = 5 * time.Minute
)

func runPKI(ctx context.Context, flags *flag.FlagSet, args []string) error {
	listen := flags.String("listen", ":8080", "address to hand out certificates on")
	if err := flags.Parse(args); err != nil {
		return err
	}
	authority, err := pki.NewAuthority()
	if err != nil {
		return err
	}
	return pki.Serve(ctx, *listen, authority)
}

func runFetch(ctx context.Context, flags *flag.FlagSet, args []string) error {
	server := flags.String("pki", "", "base URL of the certificate server")
	role := flags.String("role", "", "gateway, core or agent")
	name := flags.String("name", "", "component name; the agent ID for an agent")
	hosts := flags.String("hosts", "", "comma-separated DNS names and addresses of this component")
	out := flags.String("out", "", "directory to write to")
	assets := flags.String("copy", "", "directory to copy to <out>/bench")
	if err := flags.Parse(args); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, startupTimeout)
	defer cancel()
	request := pki.Request{Role: *role, Name: *name}
	if *hosts != "" {
		request.Hosts = strings.Split(*hosts, ",")
	}
	bundle, err := pki.Fetch(ctx, *server, request)
	if err != nil {
		return err
	}
	if err := bundle.Write(*out, *role); err != nil {
		return err
	}
	if *assets == "" {
		return nil
	}
	return os.CopyFS(*out+"/bench", os.DirFS(*assets))
}

func uplinkFlags(flags *flag.FlagSet) (config *uplink.Config, stats, mode *string) {
	config = &uplink.Config{}
	flags.StringVar(&config.Gateway, "gateway", "", "host:port of the gateway or sink")
	flags.StringVar(&config.ServerName, "server-name", "uplink-gateway", "name in the gateway's certificate")
	flags.StringVar(&config.CertDir, "cert-dir", "", "directory with agent.pem, agent-key.pem and root.pem")
	flags.StringVar(&config.AgentID, "agent-id", "", "agent ID in the certificate")
	flags.IntVar(&config.StreamsPerConnection, "streams-per-connection", defaultStreams, "cameras on one media connection")
	mode = flags.String("mode", "stream", "stream (StreamMedia) or upload (today's UploadMedia)")
	stats = flags.String("stats", defaultStats, "address of the stats server")
	return config, stats, mode
}

func runUplink(ctx context.Context, component, stats, mode string, config *uplink.Config) error {
	config.UploadMedia = mode == "upload"
	if err := config.Plan.Validate(); err != nil {
		return err
	}
	log, err := newLogger(ctx)
	if err != nil {
		return err
	}
	return serveStats(ctx, component, stats, func(ctx context.Context, m *meter.Meter, start <-chan struct{}) error {
		return uplink.Run(ctx, config, start, m, log, ready(component))
	})
}

func runGenerate(ctx context.Context, flags *flag.FlagSet, args []string) error {
	config, stats, mode := uplinkFlags(flags)
	plan := planFlags(flags)
	if err := flags.Parse(args); err != nil {
		return err
	}
	config.Plan = *plan
	return runUplink(ctx, "generator", *stats, *mode, config)
}

func runAgent(ctx context.Context, flags *flag.FlagSet, args []string) error {
	config, stats, mode := uplinkFlags(flags)
	plan := planFlags(flags)
	flags.StringVar(&config.RTSP, "rtsp", "", "host:port of the synthetic cameras")
	if err := flags.Parse(args); err != nil {
		return err
	}
	config.Plan = *plan
	return runUplink(ctx, "agent", *stats, *mode, config)
}

func runRTSP(ctx context.Context, flags *flag.FlagSet, args []string) error {
	listen := flags.String("listen", ":8554", "RTSP address")
	stats := flags.String("stats", defaultStats, "address of the stats server")
	plan := planFlags(flags)
	if err := flags.Parse(args); err != nil {
		return err
	}
	if err := plan.Validate(); err != nil {
		return err
	}
	return serveStats(ctx, "rtsp", *stats, func(ctx context.Context, m *meter.Meter, _ <-chan struct{}) error {
		return rtspsim.Serve(ctx, *listen, *plan, m, ready("rtsp"))
	})
}

func runRTSPRead(ctx context.Context, flags *flag.FlagSet, args []string) error {
	address := flags.String("rtsp", "", "host:port of the synthetic cameras")
	cameras := flags.Int("cameras", 0, "number of cameras")
	stats := flags.String("stats", defaultStats, "address of the stats server")
	if err := flags.Parse(args); err != nil {
		return err
	}
	return serveStats(ctx, "rtsp-reader", *stats, func(ctx context.Context, m *meter.Meter, start <-chan struct{}) error {
		select {
		case <-ctx.Done():
			return nil
		case <-start:
		}
		return rtspsim.Read(ctx, *address, *cameras, m, ready("rtsp-reader"))
	})
}

func runSink(ctx context.Context, flags *flag.FlagSet, args []string) error {
	listen := flags.String("listen", ":50052", "gRPC address")
	certDir := flags.String("cert-dir", "", "directory with gateway.pem, gateway-key.pem and root.pem")
	stats := flags.String("stats", defaultStats, "address of the stats server")
	if err := flags.Parse(args); err != nil {
		return err
	}
	return serveStats(ctx, "sink", *stats, func(ctx context.Context, m *meter.Meter, _ <-chan struct{}) error {
		return uplink.Sink(ctx, *listen, *certDir, m, ready("sink"))
	})
}

func runMeasure(ctx context.Context, flags *flag.FlagSet, args []string) error {
	plan := &measure.Plan{}
	load := planFlags(flags)
	flags.StringVar(&plan.Driver, "driver", "", "stats URL of the generator, agent or RTSP reader")
	flags.StringVar(&plan.Source, "source", "", "stats URL of the RTSP server; default is the driver")
	flags.StringVar(&plan.Gateway, "gateway", "", "stats URL of the gateway; empty on the direct path")
	flags.StringVar(&plan.Receiver, "receiver", "", "stats URL of core, the sink or the RTSP reader")
	flags.BoolVar(&plan.Run.Agent, "agent", false, "the driver is the agent (G4)")
	flags.BoolVar(&plan.Run.UploadMedia, "upload", false, "comparison run with UploadMedia")
	flags.Float64Var(&plan.Run.ReferenceMillicores, "reference-millicores", 0, "G1 value of the 100-stream run, for G2")
	flags.DurationVar(&plan.Settle, "settle", defaultSettle, "wait before the idle reading")
	flags.DurationVar(&plan.Warmup, "warmup", defaultWarmup, "wait between start and window")
	flags.DurationVar(&plan.Window, "window", defaultWindow, "length of the measuring window")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if plan.Source == "" {
		plan.Source = plan.Driver
	}
	plan.Run.Profile, plan.Run.Cameras = load.Profile, load.Cameras
	plan.Run.Path = verdict.PathDirect
	if plan.Gateway != "" {
		plan.Run.Path = verdict.PathGateway
	}

	ctx, cancel := context.WithTimeout(ctx, startupTimeout+plan.Settle+plan.Warmup+plan.Window+startupTimeout)
	defer cancel()
	evidence, err := measure.Measure(ctx, plan)
	if err != nil {
		return fmt.Errorf("%w: %w", errInconclusive, err)
	}
	summary := verdict.Judge(evidence)
	if err := printJSON(summary); err != nil {
		return err
	}
	if summary.Verdict != verdict.Pass {
		return verdictError{summary.Verdict}
	}
	return nil
}
