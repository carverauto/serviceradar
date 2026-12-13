package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"time"
)

const defaultStatfsTimeout = 2 * time.Second

var (
	errMissingPath    = errors.New("statfs requires a single path argument")
	errInvalidTimeout = errors.New("timeout must be positive")
	errStatfsTimeout  = errors.New("statfs timed out")
)

type statfsResult struct {
	availBlocks uint64
	blockSize   uint64
	err         error
}

func statfsPath(ctx context.Context, path string) (uint64, uint64, error) {
	ch := make(chan statfsResult, 1)
	go func() {
		blocks, blockSize, err := statfsAvailable(path)
		ch <- statfsResult{
			availBlocks: blocks,
			blockSize:   blockSize,
			err:         err,
		}
	}()

	select {
	case res := <-ch:
		return res.availBlocks, res.blockSize, res.err
	case <-ctx.Done():
		return 0, 0, fmt.Errorf("%w: %w", errStatfsTimeout, ctx.Err())
	}
}

func run(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("serviceradar-statfs", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	timeout := fs.Duration("timeout", defaultStatfsTimeout, "maximum duration to wait for statfs")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *timeout <= 0 {
		return errInvalidTimeout
	}
	if fs.NArg() != 1 {
		return errMissingPath
	}

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()

	blocks, blockSize, err := statfsPath(ctx, fs.Arg(0))
	if err != nil {
		return err
	}
	_, err = fmt.Fprintf(stdout, "%d %d\n", blocks, blockSize)
	return err
}

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "serviceradar-statfs: %v\n", err)
		os.Exit(1)
	}
}
