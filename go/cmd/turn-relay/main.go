// Command turn-relay is ServiceRadar's TURN server for WebRTC viewers. It is
// configured by environment variables; see go/pkg/turnrelay/config.go.
package main

import (
	"context"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"github.com/carverauto/serviceradar/go/pkg/turnrelay"
)

func main() {
	os.Exit(run())
}

func run() int {
	var level slog.Level

	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: &level}))

	if value := os.Getenv("LOG_LEVEL"); value != "" {
		if err := level.UnmarshalText([]byte(value)); err != nil {
			log.Error("invalid LOG_LEVEL", "error", err)
			return 1
		}
	}

	config, err := turnrelay.ConfigFromEnv(os.Getenv)
	if err != nil {
		log.Error("invalid configuration", "error", err)
		return 1
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	server, err := turnrelay.New(ctx, config, log)
	if err != nil {
		log.Error("startup failed", "error", err)
		return 1
	}

	if err := server.Run(ctx); err != nil {
		log.Error("relay failed", "error", err)
		return 1
	}

	return 0
}
