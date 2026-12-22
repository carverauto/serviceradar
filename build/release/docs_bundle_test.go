package main

import (
	"archive/tar"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const syntheticDocsChunks = "{\"chunk_key\":\"a\"}\n{\"chunk_key\":\"b\"}\n"

type docsBundleMember struct{ name, content string }

func syntheticDocsManifest(source, version string, format, count int, digest string) docsBundleMember {
	return docsBundleMember{"manifest.json", fmt.Sprintf(
		`{"source":%q,"version":%q,"commit":null,"format":%d,"chunk_count":%d,"sha256":%q}`,
		source, version, format, count, digest)}
}

func syntheticDocsBundle(t *testing.T, members ...docsBundleMember) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "docs_bundle.tar")
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	writer := tar.NewWriter(file)
	for _, member := range members {
		header := &tar.Header{Name: member.name, Typeflag: tar.TypeReg, Mode: 0o644, Size: int64(len(member.content))}
		if err := writer.WriteHeader(header); err != nil {
			t.Fatal(err)
		}
		if _, err := writer.Write([]byte(member.content)); err != nil {
			t.Fatal(err)
		}
	}
	if err := errors.Join(writer.Close(), file.Close()); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestDocsBundleIsValidatedBeforeUpload(t *testing.T) {
	digest := digestBytes([]byte(syntheticDocsChunks))
	chunks := docsBundleMember{"chunks.ndjson", syntheticDocsChunks}
	valid := syntheticDocsManifest("serviceradar-docs", "2.3.4", 1, 2, digest)
	for name, members := range map[string][]docsBundleMember{
		"valid":            {valid, chunks},
		"another release":  {syntheticDocsManifest("serviceradar-docs", "2.3.3", 1, 2, digest), chunks},
		"another source":   {syntheticDocsManifest("other-docs", "2.3.4", 1, 2, digest), chunks},
		"unknown format":   {syntheticDocsManifest("serviceradar-docs", "2.3.4", 2, 2, digest), chunks},
		"wrong count":      {syntheticDocsManifest("serviceradar-docs", "2.3.4", 1, 3, digest), chunks},
		"no chunks":        {syntheticDocsManifest("serviceradar-docs", "2.3.4", 1, 0, digestBytes(nil)), {"chunks.ndjson", ""}},
		"changed chunks":   {valid, {"chunks.ndjson", strings.Replace(syntheticDocsChunks, "b", "c", 1)}},
		"invalid manifest": {{"manifest.json", "not json"}, chunks},
		"missing manifest": {chunks},
		"missing chunks":   {valid},
		"extra member":     {valid, chunks, {"notes.txt", "extra"}},
	} {
		t.Run(name, func(t *testing.T) {
			err := validateDocsBundle(syntheticDocsBundle(t, members...), "2.3.4")
			if name == "valid" {
				if err != nil {
					t.Fatalf("valid bundle refused: %v", err)
				}
				return
			}
			if !errors.Is(err, errDocsBundle) {
				t.Fatalf("invalid bundle accepted: error=%v", err)
			}
		})
	}
}

func TestDocsBundleIsListedInSHA256SUMSWithoutASidecar(t *testing.T) {
	const bundle = "docs-bundle-2.3.4.tar"
	plan := syntheticChecksumPlan(t, bundle, "serviceradar-agent_2.3.4_amd64.deb")
	if err := requireChecksumCoverage(plan); err != nil {
		t.Fatalf("plan with the docs bundle refused: %v", err)
	}
	manifest, err := os.ReadFile(planAsset(t, plan, "SHA256SUMS").sourcePath)
	if err != nil {
		t.Fatal(err)
	}
	if want := digestBytes([]byte("synthetic bytes of "+bundle)) + "  " + bundle + "\n"; !strings.Contains(string(manifest), want) {
		t.Fatalf("SHA256SUMS = %q, want a line %q", manifest, want)
	}
	for _, asset := range plan {
		if asset.uploadName == bundle+".sha256" {
			t.Fatal("the docs bundle has a sidecar")
		}
	}
	if err := os.WriteFile(planAsset(t, plan, bundle).sourcePath, []byte("rebuilt bundle"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := requireChecksumCoverage(plan); !errors.Is(err, errChecksumCoverage) {
		t.Fatalf("docs bundle changed after hashing accepted: error=%v", err)
	}
}

func TestReleaseDocsBundleMatchesTheReleaseVersion(t *testing.T) {
	if os.Getenv("TEST_SRCDIR") == "" {
		t.Skip("requires the docs bundle declared by the Bazel target")
	}
	resolver, err := newRunfileResolver()
	if err != nil {
		t.Fatal(err)
	}
	version, err := readMaybeRunfile(resolver, "VERSION")
	if err != nil {
		t.Fatal(err)
	}
	version = strings.TrimSpace(version)
	asset, err := prepareDocsBundleArtifact(&publishContext{releaseVersion: version, resolver: resolver})
	if err != nil {
		t.Fatal(err)
	}
	if want := "docs-bundle-" + version + ".tar"; asset.uploadName != want {
		t.Fatalf("docs bundle planned as %q, want %q", asset.uploadName, want)
	}
}
