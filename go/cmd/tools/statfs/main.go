package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"time"
)

const statfsTimeout = 2 * time.Second

var (
	errMissingPath   = errors.New("statfs requires a single path argument")
	errStatfsTimeout = errors.New("statfs timed out")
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
	if len(args) != 1 {
		return errMissingPath
	}

	ctx, cancel := context.WithTimeout(context.Background(), statfsTimeout)
	defer cancel()

	blocks, blockSize, err := statfsPath(ctx, args[0])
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
