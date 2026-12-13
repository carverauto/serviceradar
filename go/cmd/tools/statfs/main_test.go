package main

import (
	"bytes"
	"errors"
	"strconv"
	"strings"
	"testing"
)

func TestStatfsPrintsAvailableBlocksAndBlockSize(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	var buf bytes.Buffer
	if err := run([]string{"-timeout", "2s", dir}, &buf); err != nil {
		t.Fatalf("run failed: %v", err)
	}

	fields := strings.Fields(buf.String())
	if len(fields) != 2 {
		t.Fatalf("expected 2 fields, got %q", buf.String())
	}
	if _, err := strconv.ParseUint(fields[0], 10, 64); err != nil {
		t.Fatalf("invalid available blocks %q: %v", fields[0], err)
	}
	blockSize, err := strconv.ParseUint(fields[1], 10, 64)
	if err != nil || blockSize == 0 {
		t.Fatalf("expected positive block size, got %q (%v)", fields[1], err)
	}
}

func TestStatfsRejectsInvalidArgsAndMissingPath(t *testing.T) {
	t.Parallel()

	var buf bytes.Buffer
	if err := run(nil, &buf); !errors.Is(err, errMissingPath) {
		t.Fatalf("expected errMissingPath, got %v", err)
	}
	if err := run([]string{"-timeout", "0s", t.TempDir()}, &buf); !errors.Is(err, errInvalidTimeout) {
		t.Fatalf("expected errInvalidTimeout, got %v", err)
	}
	if err := run([]string{"/nonexistent/serviceradar-statfs-probe"}, &buf); err == nil {
		t.Fatal("expected missing path to fail")
	}
}
