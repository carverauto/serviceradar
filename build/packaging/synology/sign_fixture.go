// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

// Command sign_fixture builds a synthetic signed Linux amd64 release fixture
// using Go's crypto/ed25519 with an ephemeral keypair for packaging tests.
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
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	flags := flag.NewFlagSet("sign_fixture", flag.ContinueOnError)
	dir := flags.String("dir", "", "output directory for release files")
	version := flags.String("version", "2.4.7", "synthetic release version")
	keyOut := flags.String("key-out", "", "path for the ephemeral Ed25519 public key")
	seedOut := flags.String("seed-out", "", "path for the raw synthetic ELF executable")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *dir == "" || *keyOut == "" || *seedOut == "" {
		return fmt.Errorf("expected --dir, --key-out, and --seed-out")
	}

	executable, err := syntheticELF()
	if err != nil {
		return err
	}
	if err := os.WriteFile(*seedOut, executable, 0o600); err != nil {
		return err
	}
	archiveBytes, err := buildTarGz(executable)
	if err != nil {
		return err
	}
	archivePath := filepath.Join(*dir, fmt.Sprintf("serviceradar-agent_%s_linux_amd64.tar.gz", *version))
	if err := os.WriteFile(archivePath, archiveBytes, 0o600); err != nil {
		return err
	}

	sum := sha256.Sum256(archiveBytes)
	digest := hex.EncodeToString(sum[:])
	manifest := map[string]any{
		"version": *version,
		"artifacts": []any{
			map[string]any{"os": "linux", "arch": "arm64"},
			map[string]any{
				"os":         "linux",
				"arch":       "amd64",
				"entrypoint": "serviceradar-agent",
				"format":     "tar.gz",
				"sha256":     digest,
				"checksums":  map[string]any{"sha256": digest},
			},
		},
	}
	canonical, err := json.Marshal(manifest)
	if err != nil {
		return err
	}
	indented, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return err
	}
	manifestPath := filepath.Join(*dir, "serviceradar-agent-release-manifest.json")
	if err := os.WriteFile(manifestPath, append(indented, '\n'), 0o600); err != nil {
		return err
	}

	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	sig := ed25519.Sign(priv, canonical)
	sigPath := filepath.Join(*dir, "serviceradar-agent-release-manifest.sig")
	if err := os.WriteFile(sigPath, []byte(base64.StdEncoding.EncodeToString(sig)+"\n"), 0o600); err != nil {
		return err
	}
	keyText := "# test-only Ed25519 key\n\n" + base64.StdEncoding.EncodeToString(pub) + "\n"
	return os.WriteFile(*keyOut, []byte(keyText), 0o600)
}

func syntheticELF() ([]byte, error) {
	var buf bytes.Buffer
	err := binary.Write(&buf, binary.LittleEndian, elf.Header64{
		Ident:   [16]byte{0x7f, 'E', 'L', 'F', 2, 1, 1},
		Type:    uint16(elf.ET_EXEC),
		Machine: uint16(elf.EM_X86_64),
		Version: 1,
		Ehsize:  64,
	})
	if err != nil {
		return nil, err
	}
	buf.WriteString("synthetic-linux-amd64-agent")
	return buf.Bytes(), nil
}

func buildTarGz(executable []byte) ([]byte, error) {
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tr := tar.NewWriter(gz)
	hdr := &tar.Header{
		Name: "serviceradar-agent",
		Mode: 0o755,
		Size: int64(len(executable)),
	}
	if err := tr.WriteHeader(hdr); err != nil {
		return nil, err
	}
	if _, err := tr.Write(executable); err != nil {
		return nil, err
	}
	if err := tr.Close(); err != nil {
		return nil, err
	}
	if err := gz.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}
