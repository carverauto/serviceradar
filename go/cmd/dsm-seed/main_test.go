// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"debug/elf"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func executable(t *testing.T, machine elf.Machine) []byte {
	t.Helper()
	var buf bytes.Buffer
	must(t, binary.Write(&buf, binary.LittleEndian, elf.Header64{
		Ident: [16]byte{0x7f, 'E', 'L', 'F', 2, 1, 1},
		Type:  uint16(elf.ET_EXEC), Machine: uint16(machine), Version: 1, Ehsize: 64,
	}))
	return buf.Bytes()
}

func tarball(t *testing.T, content []byte, entries ...string) []byte {
	t.Helper()
	var buf bytes.Buffer
	z := gzip.NewWriter(&buf)
	tr := tar.NewWriter(z)
	for _, name := range entries {
		h := &tar.Header{Name: name, Mode: 0o755, Size: int64(len(content))}
		if name == "link" {
			h.Name, h.Typeflag, h.Linkname, h.Size = "serviceradar-agent", tar.TypeSymlink, "other", 0
		}
		must(t, tr.WriteHeader(h))
		if h.Size > 0 {
			_, err := tr.Write(content)
			must(t, err)
		}
	}
	must(t, tr.Close())
	must(t, z.Close())
	return buf.Bytes()
}

// The canonical form below is deliberately independent of the CLI JSON encoder.
// The input manifest puts version first and adds whitespace as the publisher does.
func signedArgs(t *testing.T, archive []byte, version, arch string, duplicate bool) ([]string, string) {
	t.Helper()
	pub, private, err := ed25519.GenerateKey(rand.Reader)
	must(t, err)
	dir := t.TempDir()
	write := func(name string, data []byte) string {
		path := filepath.Join(dir, name)
		must(t, os.WriteFile(path, data, 0o600))
		return path
	}
	item := fmt.Sprintf(`{"arch":"%s","capabilities":["agent"],"checksums":{"sha256":"%x"},"entrypoint":"serviceradar-agent","format":"tar.gz","os":"linux","sha256":"%x"}`, arch, sha256.Sum256(archive), sha256.Sum256(archive))
	artifacts := `{"arch":"arm64","os":"linux"},` + item
	if duplicate {
		artifacts += "," + item
	}
	canonical := fmt.Sprintf(`{"artifacts":[%s],"version":%q}`, artifacts, version)
	manifest := fmt.Sprintf(`{ "version": %q, "artifacts": [%s] }`, version, artifacts)
	sig := ed25519.Sign(private, []byte(canonical))
	encode := base64.StdEncoding.EncodeToString
	output := filepath.Join(dir, "seed")
	return []string{
		"--manifest", write("manifest", []byte(manifest)),
		"--signature", write("signature", []byte(encode(sig)+"\n")),
		"--key", write("key", []byte("# package trust key\n\n"+encode(pub)+"\n")),
		"--archive", write("archive", archive),
		"--output", output,
	}, output
}

func TestExtractSignedSeed(t *testing.T) {
	body := executable(t, elf.EM_X86_64)
	args, output := signedArgs(t, tarball(t, body, "serviceradar-agent"), "9.7.3", "amd64", false)
	version, err := run(args)
	must(t, err)
	got, err := os.ReadFile(output)
	must(t, err)
	fi, err := os.Stat(output)
	must(t, err)
	if version != "9.7.3" || !bytes.Equal(got, body) || fi.Mode().Perm() != 0o755 {
		t.Fatalf("version %q, executable %x, permissions %s", version, got, fi.Mode())
	}
	must(t, os.WriteFile(output, []byte("keep"), 0o600))
	if _, err := run(args); !errors.Is(err, os.ErrExist) {
		t.Fatalf("existing destination should be refused, got %v", err)
	}
	got, err = os.ReadFile(output)
	must(t, err)
	if string(got) != "keep" {
		t.Fatal("replaced an existing output")
	}
}

func TestRejectInvalidSeed(t *testing.T) {
	const name = "serviceradar-agent"
	body := executable(t, elf.EM_X86_64)
	valid := tarball(t, body, name)
	for _, tc := range []struct {
		name          string
		archive       []byte
		version, arch string
		duplicate     bool
		alter         string
		want          error
	}{
		{"changed manifest", valid, "9.7.3", "amd64", false, "manifest", errSignature},
		{"changed archive", valid, "9.7.3", "amd64", false, "archive", errDigest},
		{"invalid key", valid, "9.7.3", "amd64", false, "key", errKey},
		{"unstable version", valid, "9.7.3-dev", "amd64", false, "", errVersion},
		{"other platform", valid, "9.7.3", "arm64", false, "", errArtifact},
		{"ambiguous platform", valid, "9.7.3", "amd64", true, "", errArtifact},
		{"symlink", tarball(t, body, "link"), "9.7.3", "amd64", false, "", errArchive},
		{"other name", tarball(t, body, "helper"), "9.7.3", "amd64", false, "", errArchive},
		{"extra member", tarball(t, body, name, "other"), "9.7.3", "amd64", false, "", errArchive},
		{"mislabeled executable", tarball(t, executable(t, elf.EM_AARCH64), name), "9.7.3", "amd64", false, "", errPlatform},
	} {
		t.Run(tc.name, func(t *testing.T) {
			args, output := signedArgs(t, tc.archive, tc.version, tc.arch, tc.duplicate)
			dir := filepath.Dir(output)
			if tc.alter != "" {
				path := filepath.Join(dir, tc.alter)
				data := []byte("altered")
				if tc.alter == "manifest" {
					raw, err := os.ReadFile(path)
					must(t, err)
					data = []byte(strings.Replace(string(raw), tc.version, "9.7.4", 1))
				}
				must(t, os.WriteFile(path, data, 0o600))
			}
			if version, err := run(args); !errors.Is(err, tc.want) || version != "" {
				t.Fatalf("expected %v and no version, got %v, %q", tc.want, err, version)
			}
			files, err := os.ReadDir(dir)
			must(t, err)
			if len(files) != 4 {
				t.Fatalf("expected only input files to remain, got %v", files)
			}
		})
	}
}
