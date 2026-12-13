package multiarch

import (
	"archive/tar"
	"compress/gzip"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// descriptor is the subset of an OCI descriptor these tests read.
type descriptor struct {
	MediaType string `json:"mediaType"`
	Digest    string `json:"digest"`
	Platform  *struct {
		OS           string `json:"os"`
		Architecture string `json:"architecture"`
		Variant      string `json:"variant"`
	} `json:"platform"`
}

type indexDoc struct {
	Manifests []descriptor `json:"manifests"`
}

type manifestDoc struct {
	Config descriptor   `json:"config"`
	Layers []descriptor `json:"layers"`
}

type configDoc struct {
	Architecture string `json:"architecture"`
	OS           string `json:"os"`
	Config       struct {
		User       string   `json:"User"`
		Entrypoint []string `json:"Entrypoint"`
		Cmd        []string `json:"Cmd"`
		Env        []string `json:"Env"`
	} `json:"config"`
}

// resolve finds a data dependency whether the test runs from the runfiles tree or from the
// execroot. Bazel does not guarantee which, and a bare relative open works only in one.
// Same helper as //rust/netprobe:static_linkage_test, for the same reason.
func resolve(t *testing.T, rel string) string {
	t.Helper()

	if _, err := os.Stat(rel); err == nil {
		return rel
	}

	srcDir := os.Getenv("TEST_SRCDIR")
	workspace := os.Getenv("TEST_WORKSPACE")
	if srcDir != "" {
		for _, candidate := range []string{
			filepath.Join(srcDir, workspace, rel),
			filepath.Join(srcDir, rel),
		} {
			if _, err := os.Stat(candidate); err == nil {
				return candidate
			}
		}
	}

	t.Fatalf("image index not found: %s (TEST_SRCDIR=%q TEST_WORKSPACE=%q)", rel, srcDir, workspace)
	return ""
}

func blobPath(root, digest string) string {
	alg, hex, found := strings.Cut(digest, ":")
	if !found {
		return filepath.Join(root, "blobs", digest)
	}
	return filepath.Join(root, "blobs", alg, hex)
}

func readJSON(t *testing.T, path string, v any) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	if err := json.Unmarshal(raw, v); err != nil {
		t.Fatalf("parse %s: %v", path, err)
	}
}

// collectPlatforms walks an index, following nested indexes, and returns every concrete
// image manifest with the platform its parent descriptor advertised.
func collectPlatforms(t *testing.T, root, digest string, plat *descriptor, out map[string]string) {
	t.Helper()

	var doc indexDoc
	readJSON(t, blobPath(root, digest), &doc)

	if len(doc.Manifests) == 0 {
		// Not an index: a concrete image manifest. Record it under its parent's platform.
		if plat == nil || plat.Platform == nil {
			t.Fatalf("image manifest %s has no platform descriptor", digest)
		}
		key := plat.Platform.OS + "/" + plat.Platform.Architecture
		if plat.Platform.Variant != "" {
			key += "/" + plat.Platform.Variant
		}
		if prev, dup := out[key]; dup {
			t.Errorf("platform %s advertised twice (%s and %s): an index with two entries for "+
				"the same platform is the bug this test exists to catch", key, prev, digest)
		}
		out[key] = digest
		return
	}

	for i := range doc.Manifests {
		d := doc.Manifests[i]
		collectPlatforms(t, root, d.Digest, &d, out)
	}
}

func openLayerTar(t *testing.T, path string) (*tar.Reader, func()) {
	t.Helper()

	f, err := os.Open(path)
	if err != nil {
		t.Fatalf("open layer %s: %v", path, err)
	}

	gz, err := gzip.NewReader(f)
	if err == nil {
		return tar.NewReader(gz), func() {
			_ = gz.Close()
			_ = f.Close()
		}
	}

	if _, err := f.Seek(0, io.SeekStart); err != nil {
		_ = f.Close()
		t.Fatalf("seek layer %s: %v", path, err)
	}
	return tar.NewReader(f), func() {
		_ = f.Close()
	}
}

func isTarEOF(err error) bool {
	return errors.Is(err, io.EOF)
}

func keys(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out
}
