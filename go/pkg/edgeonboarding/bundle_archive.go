package edgeonboarding

import (
	"archive/tar"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"slices"
	"strings"
)

// Both agent and collector downloads use one top-level package directory.
// Only read requested assets. Installation never executes downloaded scripts.
var errInvalidBundle = errors.New("invalid enrollment bundle")

type bundleFiles map[string][]byte

func readBundleArchive(body io.Reader, wanted []string) (bundleFiles, error) {
	gz, err := gzip.NewReader(body)
	if err != nil {
		return nil, fmt.Errorf("open bundle gzip: %w", err)
	}
	defer func() { _ = gz.Close() }()
	tr := tar.NewReader(gz)
	files := make(bundleFiles, len(wanted))
	var root string
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return files, nil
		}
		if err != nil {
			return nil, fmt.Errorf("read bundle tar: %w", err)
		}
		if hdr.FileInfo().IsDir() {
			continue
		}
		full := strings.TrimPrefix(hdr.Name, "./")
		if !fs.ValidPath(full) || strings.ContainsRune(full, '\\') {
			return nil, errInvalidBundle
		}
		parent, name, ok := strings.Cut(full, "/")
		if !ok || !slices.Contains(wanted, name) {
			continue
		}
		if root != "" && parent != root {
			return nil, errInvalidBundle
		}
		root = parent
		if _, seen := files[name]; seen || !hdr.FileInfo().Mode().IsRegular() {
			return nil, errInvalidBundle
		}
		data, err := io.ReadAll(tr)
		if err != nil {
			return nil, fmt.Errorf("read bundle file %s: %w", name, err)
		}
		files[name] = data
	}
}

func readBundleDirectory(dir string, wanted []string) (bundleFiles, error) {
	source, err := os.OpenRoot(dir)
	if err != nil {
		return nil, fmt.Errorf("open collector bundle: %w", err)
	}
	defer func() { _ = source.Close() }()
	files := make(bundleFiles, len(wanted))
	for _, name := range wanted {
		info, err := source.Lstat(name)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, fmt.Errorf("inspect bundle file %s: %w", name, err)
		}
		if !info.Mode().IsRegular() {
			return nil, fmt.Errorf("%w: %s is not a file", ErrCollectorBundleIncomplete, name)
		}
		data, err := source.ReadFile(name)
		if err != nil {
			return nil, fmt.Errorf("read bundle file %s: %w", name, err)
		}
		files[name] = data
	}
	return files, nil
}
