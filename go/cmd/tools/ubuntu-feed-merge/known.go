package main

import (
	"bufio"
	"errors"
	"io"
	"os"
	"strings"
)

// knownDocument holds the SHA-256 of the source documents a CVE was stored from.
// An empty digest means the CVE had no document of that kind.
type knownDocument struct {
	osv, vex string
}

type knownDocuments map[string]knownDocument

// A line is at most a CVE, two digests and two tabs. The margin covers long CVE
// sequence numbers.
const maxKnownDocumentLineBytes = 256

// readKnownDocuments reads "CVE<TAB>OSV digest<TAB>VEX digest" lines. An empty
// path means every document is projected.
func readKnownDocuments(path string, lim limits) (knownDocuments, error) {
	if path == "" {
		return nil, nil
	}
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() {
		return nil, newDiagnostic("invalid known documents file")
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()

	known := make(knownDocuments)
	reader := bufio.NewReaderSize(file, maxKnownDocumentLineBytes)
	for {
		line, err := reader.ReadSlice('\n')
		if errors.Is(err, io.EOF) && len(line) == 0 {
			return known, nil
		}
		if err != nil {
			return nil, newDiagnostic("invalid known documents line")
		}
		cve, document, ok := parseKnownDocument(strings.TrimSuffix(string(line), "\n"))
		if _, duplicate := known[cve]; !ok || duplicate {
			return nil, newDiagnostic("invalid known documents line")
		}
		if int64(len(known)) >= lim.members {
			return nil, newDiagnostic("known documents cap exceeded")
		}
		known[cve] = document
	}
}

func parseKnownDocument(line string) (string, knownDocument, bool) {
	fields := strings.Split(line, "\t")
	if len(fields) != 3 || !cveName.MatchString(fields[0]) {
		return "", knownDocument{}, false
	}
	document := knownDocument{osv: fields[1], vex: fields[2]}
	if document == (knownDocument{}) || !optionalSHA256(document.osv) || !optionalSHA256(document.vex) {
		return "", knownDocument{}, false
	}
	return fields[0], document, true
}

func optionalSHA256(value string) bool {
	_, err := decodeHexDigest(value, true)
	return err == nil
}

func (known knownDocuments) match(cve string, osvRaw, vexRaw []byte) bool {
	document, ok := known[cve]
	return ok && document == knownDocument{osv: optionalDigest(osvRaw), vex: optionalDigest(vexRaw)}
}

func optionalDigest(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	return digestHex(raw)
}
