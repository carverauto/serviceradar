package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	knownFirstCVE  = "CVE-2099-9301"
	knownSecondCVE = "CVE-2099-9302"
)

func sha256Hex(body string) string {
	sum := sha256.Sum256([]byte(body))
	return hex.EncodeToString(sum[:])
}

func preparedKnownPair(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	osv := archive(t, dir, "osv.tar.xz", []entry{
		{syntheticOSVPath(knownFirstCVE), validOSV(knownFirstCVE)},
		{syntheticOSVPath(knownSecondCVE), validOSV(knownSecondCVE)},
	})
	vex := archive(t, dir, "vex.tar.xz", []entry{
		{syntheticVEXPath(knownFirstCVE), validVEX(knownFirstCVE)},
		{syntheticVEXPath(knownSecondCVE), validVEX(knownSecondCVE)},
	})
	prepared := filepath.Join(dir, "prepared")
	if err := prepare(osv, vex, prepared, defaultLimits()); err != nil {
		t.Fatal(err)
	}
	return prepared
}

func streamWithKnown(t *testing.T, prepared, known string) (int, [][]byte, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "known.tsv")
	if err := os.WriteFile(path, []byte(known), 0o600); err != nil {
		t.Fatal(err)
	}
	var out, stderr bytes.Buffer
	code := runWithInput([]string{"stream", "--prepared-dir", prepared, "--known-documents", path}, nil, &out, &stderr)
	return code, readFrames(t, out.Bytes()), stderr.String()
}

func TestStreamReportsKnownDocumentsAsUnchanged(t *testing.T) {
	prepared := preparedKnownPair(t)
	current := strings.Join([]string{knownFirstCVE, sha256Hex(validOSV(knownFirstCVE)), sha256Hex(validVEX(knownFirstCVE))}, "\t") + "\n"

	code, frames, stderr := streamWithKnown(t, prepared, current)
	if code != 0 || len(frames) != 3 {
		t.Fatalf("code %d, %d frames, stderr %q", code, len(frames), stderr)
	}
	if got := string(frames[0]); got != "\x03"+`{"cve":"`+knownFirstCVE+`"}` {
		t.Fatalf("unchanged frame = %q", got)
	}

	// Both records reference the same products. The first one was not projected,
	// so the second has to carry the definitions itself.
	var second testProjectedRecord
	if frames[1][0] != recordFrame || json.Unmarshal(frames[1][1:], &second) != nil {
		t.Fatalf("second frame = %q", frames[1])
	}
	if second.CVEID != knownSecondCVE || len(second.Products) == 0 || len(second.ProductSets) == 0 {
		t.Fatalf("projected record = %s with %d products, %d sets", second.CVEID, len(second.Products), len(second.ProductSets))
	}

	var terminal struct {
		testTerminal
		RecordCount    int64 `json:"record_count"`
		UnchangedCount int64 `json:"unchanged_count"`
	}
	if err := json.Unmarshal(frames[2][1:], &terminal); err != nil {
		t.Fatal(err)
	}
	if terminal.RecordCount != 2 || terminal.UnchangedCount != 1 || terminal.OSVDocumentCount != 1 || terminal.EmittedFrameCount != 3 {
		t.Fatalf("terminal = %#v", terminal)
	}
}

func TestStreamProjectsEveryDocumentThatDiffersFromTheKnownOne(t *testing.T) {
	prepared := preparedKnownPair(t)
	osv, vex := sha256Hex(validOSV(knownFirstCVE)), sha256Hex(validVEX(knownFirstCVE))
	other := strings.Repeat("a", 64)

	for name, fields := range map[string][]string{
		"OSV changed":      {knownFirstCVE, other, vex},
		"VEX changed":      {knownFirstCVE, osv, other},
		"VEX is new":       {knownFirstCVE, osv, ""},
		"OSV is new":       {knownFirstCVE, "", vex},
		"another CVE":      {"CVE-2099-9399", osv, vex},
		"nothing is known": nil,
	} {
		t.Run(name, func(t *testing.T) {
			known := ""
			if fields != nil {
				known = strings.Join(fields, "\t") + "\n"
			}
			code, frames, stderr := streamWithKnown(t, prepared, known)
			if code != 0 || len(frames) != 3 || frames[0][0] != recordFrame || frames[1][0] != recordFrame {
				t.Fatalf("code %d, frame types %v, stderr %q", code, frameTypes(frames), stderr)
			}
		})
	}
}

func TestStreamRejectsMalformedKnownDocumentsBeforeAnyFrame(t *testing.T) {
	prepared := preparedKnownPair(t)
	digest := strings.Repeat("a", 64)

	for name, known := range map[string]string{
		"missing column": knownFirstCVE + "\t" + digest + "\n",
		"bad CVE":        "CVE-1\t" + digest + "\t" + digest + "\n",
		"bad digest":     knownFirstCVE + "\t" + strings.Repeat("g", 64) + "\t" + digest + "\n",
		"no digest":      knownFirstCVE + "\t\t\n",
		"duplicate":      strings.Repeat(knownFirstCVE+"\t"+digest+"\t"+digest+"\n", 2),
		"truncated line": knownFirstCVE + "\t" + digest + "\t" + digest,
		"oversized line": knownFirstCVE + "\t" + strings.Repeat("a", 4096) + "\t\n",
	} {
		t.Run(name, func(t *testing.T) {
			code, frames, stderr := streamWithKnown(t, prepared, known)
			if code != 1 || len(frames) != 0 || !strings.Contains(stderr, "known documents") {
				t.Fatalf("code %d, %d frames, stderr %q", code, len(frames), stderr)
			}
		})
	}
}
