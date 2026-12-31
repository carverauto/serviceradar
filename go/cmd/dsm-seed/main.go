// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

// Command dsm-seed extracts a signed agent release for DSM package assembly.
package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/ed25519"
	"crypto/sha256"
	"debug/elf"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

const (
	entrypoint = "serviceradar-agent"
	maxBytes   = 256 << 20 // Same archive size limit as the agent updater.
)

var (
	errUsage     = errors.New("expected --manifest, --signature, --key, --archive and --output")
	errKey       = errors.New("invalid release verification public key")
	errSignature = errors.New("release manifest signature verification failed")
	errVersion   = errors.New("expected a stable numeric release version")
	errArtifact  = errors.New("expected one signed linux/amd64 agent tar.gz artifact")
	errDigest    = errors.New("archive does not match signed SHA-256")
	errArchive   = errors.New("expected a single regular serviceradar-agent executable")
	errPlatform  = errors.New("expected an x86-64 ELF executable")
)

func main() {
	version, err := run(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println(version)
}

func run(args []string) (string, error) {
	flags := flag.NewFlagSet("dsm-seed", flag.ContinueOnError)
	manifest := flags.String("manifest", "", "managed agent release manifest")
	signature := flags.String("signature", "", "detached base64 signature")
	key := flags.String("key", "", "trusted release signing public key file")
	archive := flags.String("archive", "", "Linux amd64 release archive")
	output := flags.String("output", "", "new path for the verified seed")
	if err := flags.Parse(args); err != nil {
		return "", err
	}
	if flags.NArg() != 0 || *manifest == "" || *signature == "" || *key == "" || *archive == "" || *output == "" {
		return "", errUsage
	}

	payload, err := verifyManifest(*manifest, *signature, *key)
	if err != nil {
		return "", err
	}
	version, _ := payload["version"].(string)
	if !regexp.MustCompile(`^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$`).MatchString(version) {
		return "", errVersion
	}
	digest, err := selectDigest(payload)
	if err != nil {
		return "", err
	}
	if err := extractSeed(*archive, digest, *output); err != nil {
		return "", err
	}
	return version, nil
}

func verifyManifest(manifest, signature, key string) (map[string]any, error) {
	raw, err := os.ReadFile(manifest)
	if err != nil {
		return nil, err
	}
	var payload map[string]any
	if err := json.Unmarshal(raw, &payload); err != nil {
		return nil, err
	}
	// The publisher signs compact JSON with sorted map keys but ships indented
	// JSON. Use the same map for verification and artifact selection.
	canonical, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	public, err := verificationKey(key)
	if err != nil {
		return nil, err
	}
	encoded, err := os.ReadFile(signature)
	if err != nil {
		return nil, err
	}
	sig, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(encoded)))
	if err != nil || !ed25519.Verify(public, canonical, sig) {
		return nil, errSignature
	}
	return payload, nil
}

func verificationKey(path string) (ed25519.PublicKey, error) {
	content, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	for line := range strings.Lines(string(content)) {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		public, err := base64.StdEncoding.DecodeString(line)
		if err != nil || len(public) != ed25519.PublicKeySize {
			return nil, errKey
		}
		return public, nil
	}
	return nil, errKey
}

func selectDigest(payload map[string]any) (string, error) {
	var digest string
	artifacts, _ := payload["artifacts"].([]any)
	for _, item := range artifacts {
		a, _ := item.(map[string]any)
		if a["os"] != "linux" || a["arch"] != "amd64" || a["entrypoint"] != entrypoint || a["format"] != "tar.gz" {
			continue
		}
		if digest != "" {
			return "", errArtifact
		}
		digest, _ = a["sha256"].(string)
		checksums, _ := a["checksums"].(map[string]any)
		if len(digest) != 2*sha256.Size || checksums["sha256"] != digest {
			return "", errArtifact
		}
	}
	if digest == "" {
		return "", errArtifact
	}
	return digest, nil
}

func extractSeed(archive, digest, output string) error {
	file, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()

	// Unpack exactly the bytes verified below, even if the input changes.
	compressed, err := io.ReadAll(io.LimitReader(file, maxBytes+1))
	if err != nil {
		return err
	}
	sum := sha256.Sum256(compressed)
	if len(compressed) > maxBytes || hex.EncodeToString(sum[:]) != digest {
		return errDigest
	}

	temp, err := os.CreateTemp(filepath.Dir(output), ".dsm-seed-*")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(temp.Name()) }()
	if err := unpack(compressed, temp); err != nil {
		_ = temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	// Publish only the complete executable, without replacing an existing file.
	return os.Link(temp.Name(), output)
}

func unpack(compressed []byte, dest *os.File) error {
	z, err := gzip.NewReader(bytes.NewReader(compressed))
	if err != nil {
		return err
	}
	defer func() { _ = z.Close() }()
	tr := tar.NewReader(z)
	h, err := tr.Next()
	if err != nil || h.Typeflag != tar.TypeReg || h.Name != entrypoint || h.Size <= 0 || h.Size > maxBytes {
		return errArchive
	}
	if _, err := io.CopyN(dest, tr, h.Size); err != nil {
		return err
	}
	if _, err := tr.Next(); !errors.Is(err, io.EOF) {
		return errArchive
	}
	// Consume the gzip trailer to check its CRC.
	if _, err := io.Copy(io.Discard, z); err != nil {
		return err
	}
	binary, err := elf.NewFile(dest)
	if err != nil || binary.Class != elf.ELFCLASS64 || binary.Machine != elf.EM_X86_64 ||
		binary.Data != elf.ELFDATA2LSB || (binary.Type != elf.ET_EXEC && binary.Type != elf.ET_DYN) {
		return errPlatform
	}
	return dest.Chmod(0o755)
}
