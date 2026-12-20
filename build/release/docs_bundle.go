package main

import (
	"archive/tar"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
)

const (
	docsBundleRunfile = "docs/docs_bundle.tar"
	docsBundleSource  = "serviceradar-docs"
	docsBundleFormat  = 1
)

var errDocsBundle = errors.New("invalid docs bundle")

type docsBundleManifest struct {
	Source     string `json:"source"`
	Version    string `json:"version"`
	Format     int    `json:"format"`
	ChunkCount int    `json:"chunk_count"`
	SHA256     string `json:"sha256"`
}

// prepareDocsBundleArtifact plans the upload of the docs search bundle, the same
// file the core-elx image carries, under its release asset name.
func prepareDocsBundleArtifact(ctx *publishContext) (uploadAsset, error) {
	path, err := ctx.resolver.resolve(docsBundleRunfile)
	if err != nil {
		return uploadAsset{}, fmt.Errorf("missing docs bundle: %w", err)
	}
	if err := validateDocsBundle(path, ctx.releaseVersion); err != nil {
		return uploadAsset{}, err
	}
	return uploadAsset{sourcePath: path, uploadName: "docs-bundle-" + ctx.releaseVersion + ".tar"}, nil
}

// validateDocsBundle checks that the bundle belongs to this release and that its
// chunks are the ones its manifest describes.
func validateDocsBundle(path, version string) error {
	manifestBytes, chunks, err := readDocsBundle(path)
	if err != nil {
		return err
	}
	var manifest docsBundleManifest
	if err := json.Unmarshal(manifestBytes, &manifest); err != nil {
		return fmt.Errorf("%w: manifest.json: %w", errDocsBundle, err)
	}
	if manifest.Source != docsBundleSource || manifest.Format != docsBundleFormat {
		return fmt.Errorf("%w: source %q format %d, want %q format %d", errDocsBundle,
			manifest.Source, manifest.Format, docsBundleSource, docsBundleFormat)
	}
	if manifest.Version != version {
		return fmt.Errorf("%w: version %q does not match release %q", errDocsBundle, manifest.Version, version)
	}
	digest := sha256.Sum256(chunks)
	if manifest.SHA256 != hex.EncodeToString(digest[:]) {
		return fmt.Errorf("%w: chunks.ndjson does not match the manifest sha256", errDocsBundle)
	}
	if count := bytes.Count(chunks, []byte("\n")); count == 0 || manifest.ChunkCount != count {
		return fmt.Errorf("%w: manifest counts %d chunks, chunks.ndjson has %d", errDocsBundle, manifest.ChunkCount, count)
	}
	return nil
}

// readDocsBundle returns the two members of a bundle and refuses any other layout.
func readDocsBundle(path string) (manifest, chunks []byte, err error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer func() { _ = file.Close() }()
	reader := tar.NewReader(file)
	members := make([][]byte, 0, 2)
	for _, name := range []string{"manifest.json", "chunks.ndjson"} {
		header, err := reader.Next()
		if err != nil {
			return nil, nil, fmt.Errorf("%w: reading %s: %w", errDocsBundle, name, err)
		}
		if header.Name != name || header.Typeflag != tar.TypeReg {
			return nil, nil, fmt.Errorf("%w: found member %q, want the regular file %s", errDocsBundle, header.Name, name)
		}
		data, err := io.ReadAll(reader)
		if err != nil {
			return nil, nil, fmt.Errorf("%w: reading %s: %w", errDocsBundle, name, err)
		}
		members = append(members, data)
	}
	if _, err := reader.Next(); !errors.Is(err, io.EOF) {
		return nil, nil, fmt.Errorf("%w: unexpected data after chunks.ndjson", errDocsBundle)
	}
	return members[0], members[1], nil
}
