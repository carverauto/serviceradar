// Command onvif-replayer serves an ONVIF Profile S/T SOAP camera facade backed
// by looping H.264 RTSP streams via MediaMTX and ffmpeg.
package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	onvifreplayer "github.com/carverauto/serviceradar/demo/onvif-replayer"
)

func main() {
	os.Exit(run())
}

func run() int {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	cfg, err := onvifreplayer.ConfigFromEnv()
	if err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "onvif-replayer: %v\n", err)
		return 1
	}
	return onvifreplayer.Run(ctx, cfg, os.Stdout, os.Stderr)
}
