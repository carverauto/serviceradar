package main

import (
	"bytes"
	"encoding/json"
	"io"
	"strconv"
	"strings"
)

const (
	maxJSONNesting           = 256
	maxJSONTokensPerDocument = 8_000_000
	maxOSVRangeEntries       = 2
	maxOSVRangeEvents        = 2
	maxOSVEventFields        = 2
	maxJSONFieldBytes        = 4 << 10
	maxJSONIntegerBytes      = 20
	maxJSONObjectFields      = 4 << 10
	maxJSONStoredFields      = 64 << 10
	maxJSONStoredFieldBytes  = 8 << 20
	inlineContainerFields    = 16
	fieldSeparator           = "\x00"
	osvDocumentFields        = "id\x00details\x00aliases\x00upstream\x00related\x00severity\x00published\x00modified\x00withdrawn\x00affected\x00references"
	osvAffectedFields        = "package\x00ranges\x00versions\x00ecosystem_specific"
	osvPackageFields         = "ecosystem\x00name\x00purl"
	osvRangeFields           = "type\x00events"
	osvEcosystemFields       = "binaries"
	osvBinaryFields          = "binary_name\x00binary_version"
	osvSeverityFields        = "type\x00score"
	osvReferenceFields       = "type\x00url"
	vexContextField          = "@context"
	vexIDField               = "@id"
	vexAuthorField           = "author"
	vexTimestampField        = "timestamp"
	vexLastUpdatedField      = "last_updated"
	vexVersionField          = "version"
	vexDocumentFields        = vexContextField + fieldSeparator + vexIDField + "\x00author\x00timestamp\x00last_updated\x00version\x00metadata\x00statements"
	vexMetadataFieldNames    = vexContextField + fieldSeparator + vexIDField + "\x00author\x00timestamp\x00last_updated\x00version"
	vexStatementFields       = "vulnerability\x00timestamp\x00last_updated\x00action_statement_timestamp\x00version\x00products\x00status\x00justification\x00status_notes\x00action_statement\x00impact_statement"
	vexVulnerabilityFields   = vexIDField + "\x00name\x00description\x00aliases"
	vexProductFields         = vexIDField + "\x00identifiers\x00subcomponents"
	vexIdentifierFields      = "purl"
)

type documentStructure struct {
	osvID string
	vex   vexStructure
}

type vexStructure struct {
	statementsPresent bool
	statementCount    int64
	top               vexMetadataFields
	metadataPresent   bool
	metadata          vexMetadataFields
}

type vexMetadataFields struct {
	context        string
	contextPresent bool
	id             string
	idPresent      bool
	author         string
	authorPresent  bool
	timestamp      string
	timestampSet   bool
	lastUpdated    string
	lastUpdatedSet bool
	version        int64
	versionPresent bool
}

type structuralPreflight struct {
	raw              []byte
	pos              int
	limits           projectionLimits
	tokens           int64
	nesting          int
	logicalProducts  int64
	containers       []jsonContainer
	storedFields     int64
	storedFieldBytes int64
}

type jsonContainer struct {
	delimiter    byte
	hasElements  bool
	inlineFields [inlineContainerFields][]byte
	inlineCount  int
	fields       map[string]struct{}
	fieldBytes   int64
}

func preflightDocumentStructure(kind, cve string, raw []byte, limits projectionLimits) (documentStructure, error) {
	if limits.logicalProducts <= 0 || limits.assertions <= 0 || limits.jsonTokens <= 0 || limits.jsonNesting <= 0 {
		return documentStructure{}, newDiagnostic("invalid projection limits")
	}
	preflight := structuralPreflight{
		raw:        raw,
		limits:     limits,
		containers: make([]jsonContainer, 0, 16),
	}
	var structure documentStructure
	var err error
	switch kind {
	case osvKind:
		structure.osvID, err = preflight.scanOSVDocument()
		if err == nil && structure.osvID != "UBUNTU-"+cve {
			err = newDiagnostic("OSV identity mismatch")
		}
	case vexKind:
		structure.vex, err = preflight.scanVEXDocument(cve)
	default:
		err = newDiagnostic("unknown advisory document kind")
	}
	if err != nil {
		return documentStructure{}, err
	}
	if err := preflight.finish(); err != nil {
		return documentStructure{}, err
	}
	return structure, nil
}

func (preflight *structuralPreflight) skipWhitespace() {
	raw := preflight.raw
	i := preflight.pos
	n := len(raw)
	for i < n {
		switch raw[i] {
		case ' ', '\t', '\r', '\n':
			i++
		default:
			preflight.pos = i
			return
		}
	}
	preflight.pos = i
}

func (preflight *structuralPreflight) reserveToken() error {
	if preflight.tokens >= preflight.limits.jsonTokens {
		return newDiagnostic("JSON token cap exceeded")
	}
	preflight.tokens++
	return nil
}

func (preflight *structuralPreflight) finish() error {
	preflight.skipWhitespace()
	if preflight.pos == len(preflight.raw) {
		return nil
	}
	return newDiagnostic("multiple JSON values")
}

// hasMore checks if the current container has another element/field, consuming
// the separating comma when needed.
func (preflight *structuralPreflight) hasMore(closeDelim byte) (bool, error) {
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) {
		return false, io.ErrUnexpectedEOF
	}
	c := preflight.raw[preflight.pos]
	container := &preflight.containers[len(preflight.containers)-1]
	if c == closeDelim {
		return false, nil
	}
	if container.hasElements {
		if c != ',' {
			return false, newDiagnostic("invalid JSON structure")
		}
		preflight.pos++
		preflight.skipWhitespace()
		if preflight.pos >= len(preflight.raw) {
			return false, io.ErrUnexpectedEOF
		}
		if preflight.raw[preflight.pos] == closeDelim {
			return false, newDiagnostic("invalid JSON structure")
		}
	}
	container.hasElements = true
	return true, nil
}

func (preflight *structuralPreflight) startContainer(want byte, allowNull bool) (bool, error) {
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) {
		return false, io.EOF
	}
	c := preflight.raw[preflight.pos]
	if c == 'n' && allowNull {
		if err := preflight.consumeNull(); err != nil {
			return false, err
		}
		return false, nil
	}
	if c != want {
		return false, newDiagnostic("invalid JSON structure")
	}
	if err := preflight.reserveToken(); err != nil {
		return false, err
	}
	preflight.pos++
	if preflight.nesting >= preflight.limits.jsonNesting {
		return false, newDiagnostic("JSON nesting cap exceeded")
	}
	preflight.nesting++
	preflight.containers = append(preflight.containers, jsonContainer{delimiter: want})
	return true, nil
}

func (preflight *structuralPreflight) finishContainer(want byte) error {
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) {
		return io.ErrUnexpectedEOF
	}
	if preflight.raw[preflight.pos] != want {
		return newDiagnostic("invalid JSON structure")
	}
	if err := preflight.reserveToken(); err != nil {
		return err
	}
	preflight.pos++
	if preflight.nesting <= 0 || len(preflight.containers) != preflight.nesting || preflight.containers[len(preflight.containers)-1].delimiter != matchingOpenDelimiter(want) {
		return newDiagnostic("invalid JSON structure")
	}
	last := len(preflight.containers) - 1
	container := &preflight.containers[last]
	fieldCount := int64(container.inlineCount + len(container.fields))
	if preflight.storedFields < fieldCount || container.fieldBytes < 0 || preflight.storedFieldBytes < container.fieldBytes {
		return newDiagnostic("invalid JSON field storage accounting")
	}
	preflight.storedFields -= fieldCount
	preflight.storedFieldBytes -= container.fieldBytes
	preflight.nesting--
	*container = jsonContainer{}
	preflight.containers = preflight.containers[:last]
	return nil
}

func matchingOpenDelimiter(close byte) byte {
	if close == '}' {
		return '{'
	}
	return '['
}

// scanStringBytes scans a JSON string token starting at preflight.pos (which must
// point to '"'). For unescaped ASCII strings (the overwhelmingly common case), it
// returns a zero-copy slice into preflight.raw. For strings containing escapes or
// non-ASCII bytes, it decodes via json.Unmarshal for exact encoding/json parity.
func (preflight *structuralPreflight) scanStringBytes() ([]byte, error) {
	if err := preflight.reserveToken(); err != nil {
		return nil, err
	}
	raw := preflight.raw
	start := preflight.pos
	if start >= len(raw) || raw[start] != '"' {
		return nil, newDiagnostic("invalid JSON string")
	}
	i := start + 1
	n := len(raw)
	needsDecode := false
	for i < n {
		c := raw[i]
		if c == '"' {
			preflight.pos = i + 1
			if !needsDecode {
				return raw[start+1 : i], nil
			}
			var decoded string
			if err := json.Unmarshal(raw[start:i+1], &decoded); err != nil {
				return nil, err
			}
			return []byte(decoded), nil
		}
		if c == '\\' {
			needsDecode = true
			i += 2
			continue
		}
		if c < 0x20 {
			return nil, newDiagnostic("invalid JSON string")
		}
		if c >= 0x80 {
			needsDecode = true
		}
		i++
	}
	return nil, io.ErrUnexpectedEOF
}

func (preflight *structuralPreflight) consumeNull() error {
	if err := preflight.reserveToken(); err != nil {
		return err
	}
	if preflight.pos+4 > len(preflight.raw) ||
		preflight.raw[preflight.pos] != 'n' ||
		preflight.raw[preflight.pos+1] != 'u' ||
		preflight.raw[preflight.pos+2] != 'l' ||
		preflight.raw[preflight.pos+3] != 'l' {
		return newDiagnostic("invalid JSON structure")
	}
	preflight.pos += 4
	return nil
}

func (preflight *structuralPreflight) consumeBool() error {
	if err := preflight.reserveToken(); err != nil {
		return err
	}
	rem := preflight.raw[preflight.pos:]
	if len(rem) >= 4 && rem[0] == 't' && rem[1] == 'r' && rem[2] == 'u' && rem[3] == 'e' {
		preflight.pos += 4
		return nil
	}
	if len(rem) >= 5 && rem[0] == 'f' && rem[1] == 'a' && rem[2] == 'l' && rem[3] == 's' && rem[4] == 'e' {
		preflight.pos += 5
		return nil
	}
	return newDiagnostic("invalid JSON structure")
}

func (preflight *structuralPreflight) scanNumberBytes() ([]byte, error) {
	if err := preflight.reserveToken(); err != nil {
		return nil, err
	}
	raw := preflight.raw
	start := preflight.pos
	i := start
	n := len(raw)
	if i < n && raw[i] == '-' {
		i++
	}
	if i >= n {
		return nil, newDiagnostic("invalid JSON number")
	}
	if raw[i] == '0' {
		i++
	} else if raw[i] >= '1' && raw[i] <= '9' {
		i++
		for i < n && raw[i] >= '0' && raw[i] <= '9' {
			i++
		}
	} else {
		return nil, newDiagnostic("invalid JSON number")
	}
	if i < n && raw[i] == '.' {
		i++
		if i >= n || raw[i] < '0' || raw[i] > '9' {
			return nil, newDiagnostic("invalid JSON number")
		}
		for i < n && raw[i] >= '0' && raw[i] <= '9' {
			i++
		}
	}
	if i < n && (raw[i] == 'e' || raw[i] == 'E') {
		i++
		if i < n && (raw[i] == '+' || raw[i] == '-') {
			i++
		}
		if i >= n || raw[i] < '0' || raw[i] > '9' {
			return nil, newDiagnostic("invalid JSON number")
		}
		for i < n && raw[i] >= '0' && raw[i] <= '9' {
			i++
		}
	}
	preflight.pos = i
	return raw[start:i], nil
}

func (preflight *structuralPreflight) nextFieldNameBytes() ([]byte, error) {
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) {
		return nil, io.ErrUnexpectedEOF
	}
	if preflight.raw[preflight.pos] != '"' {
		return nil, newDiagnostic("invalid JSON object field")
	}
	field, err := preflight.scanStringBytes()
	if err != nil {
		return nil, err
	}
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) || preflight.raw[preflight.pos] != ':' {
		return nil, newDiagnostic("invalid JSON structure")
	}
	preflight.pos++
	if len(field) > maxJSONFieldBytes {
		return nil, newDiagnostic("JSON object field cap exceeded")
	}
	if preflight.nesting <= 0 || len(preflight.containers) != preflight.nesting {
		return nil, newDiagnostic("JSON object field outside object")
	}
	container := &preflight.containers[len(preflight.containers)-1]
	if container.delimiter != '{' {
		return nil, newDiagnostic("JSON object field outside object")
	}
	if container.fields == nil {
		for i := 0; i < container.inlineCount; i++ {
			if bytes.Equal(container.inlineFields[i], field) {
				return nil, diagnosticf("duplicate JSON field %q", string(field))
			}
		}
		if container.inlineCount >= maxJSONObjectFields || preflight.storedFields >= maxJSONStoredFields || int64(len(field)) > maxJSONStoredFieldBytes-preflight.storedFieldBytes {
			return nil, newDiagnostic("JSON object field storage cap exceeded")
		}
		if container.inlineCount < inlineContainerFields {
			container.inlineFields[container.inlineCount] = field
			container.inlineCount++
		} else {
			container.fields = make(map[string]struct{}, inlineContainerFields*2)
			for i := 0; i < container.inlineCount; i++ {
				container.fields[string(container.inlineFields[i])] = struct{}{}
			}
			container.inlineCount = 0
			container.fields[string(field)] = struct{}{}
		}
	} else {
		if _, exists := container.fields[string(field)]; exists {
			return nil, diagnosticf("duplicate JSON field %q", string(field))
		}
		if len(container.fields) >= maxJSONObjectFields || preflight.storedFields >= maxJSONStoredFields || int64(len(field)) > maxJSONStoredFieldBytes-preflight.storedFieldBytes {
			return nil, newDiagnostic("JSON object field storage cap exceeded")
		}
		container.fields[string(field)] = struct{}{}
	}
	container.fieldBytes += int64(len(field))
	preflight.storedFields++
	preflight.storedFieldBytes += int64(len(field))
	return field, nil
}

func canonicalFieldBytes(field []byte, known string) (string, error) {
	rem := known
	for {
		candidate, next, found := strings.Cut(rem, fieldSeparator)
		if len(field) == len(candidate) && bytesEqualString(field, candidate) {
			return candidate, nil
		}
		if !found {
			break
		}
		rem = next
	}
	// Slow path: check case-insensitive match to reject noncanonical spellings.
	fieldStr := string(field)
	rem = known
	for {
		candidate, next, found := strings.Cut(rem, fieldSeparator)
		if strings.EqualFold(fieldStr, candidate) {
			return "", diagnosticf("noncanonical JSON field %q", fieldStr)
		}
		if !found {
			break
		}
		rem = next
	}
	return "", nil
}

func bytesEqualString(b []byte, s string) bool {
	if len(b) != len(s) {
		return false
	}
	for i := 0; i < len(b); i++ {
		if b[i] != s[i] {
			return false
		}
	}
	return true
}

func (preflight *structuralPreflight) skipValue() error {
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) {
		return io.ErrUnexpectedEOF
	}
	switch preflight.raw[preflight.pos] {
	case '{':
		started, err := preflight.startContainer('{', false)
		if err != nil || !started {
			return err
		}
		for {
			more, err := preflight.hasMore('}')
			if err != nil {
				return err
			}
			if !more {
				break
			}
			if _, err := preflight.nextFieldNameBytes(); err != nil {
				return err
			}
			if err := preflight.skipValue(); err != nil {
				return err
			}
		}
		return preflight.finishContainer('}')
	case '[':
		started, err := preflight.startContainer('[', false)
		if err != nil || !started {
			return err
		}
		for {
			more, err := preflight.hasMore(']')
			if err != nil {
				return err
			}
			if !more {
				break
			}
			if err := preflight.skipValue(); err != nil {
				return err
			}
		}
		return preflight.finishContainer(']')
	case '"':
		_, err := preflight.scanStringBytes()
		return err
	case 't', 'f':
		return preflight.consumeBool()
	case 'n':
		return preflight.consumeNull()
	case '-', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9':
		_, err := preflight.scanNumberBytes()
		return err
	default:
		return newDiagnostic("invalid JSON structure")
	}
}

func (preflight *structuralPreflight) scanCappedArray(allowNull bool, limit int64, capError string, scanElement func() error) (int64, error) {
	started, err := preflight.startContainer('[', allowNull)
	if err != nil || !started {
		return 0, err
	}
	var count int64
	for {
		more, err := preflight.hasMore(']')
		if err != nil {
			return 0, err
		}
		if !more {
			break
		}
		if limit < 0 || count >= limit {
			return 0, newDiagnostic(capError)
		}
		count++
		if scanElement == nil {
			err = preflight.skipValue()
		} else {
			err = scanElement()
		}
		if err != nil {
			return 0, err
		}
	}
	if err := preflight.finishContainer(']'); err != nil {
		return 0, err
	}
	return count, nil
}

func (preflight *structuralPreflight) scanBoundedStringArray(allowNull bool, countLimit int64, countError string, stringLimit int, stringError string) (int64, error) {
	return preflight.scanCappedArray(allowNull, countLimit, countError, func() error {
		return preflight.checkBoundedString(stringLimit, stringError)
	})
}

func (preflight *structuralPreflight) reserveLogicalProduct() error {
	if preflight.limits.logicalProducts <= 0 || preflight.logicalProducts >= preflight.limits.logicalProducts {
		return newDiagnostic("logical product cap exceeded")
	}
	preflight.logicalProducts++
	return nil
}

func (preflight *structuralPreflight) scanOSVDocument() (string, error) {
	started, err := preflight.startContainer('{', false)
	if err != nil || !started {
		return "", err
	}
	id := ""
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return "", err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return "", err
		}
		field, err := canonicalFieldBytes(rawField, osvDocumentFields)
		if err != nil {
			return "", err
		}
		switch field {
		case "id":
			id, err = preflight.readBoundedString(maxEvidenceBytes, "OSV identity component cap exceeded")
		case "details":
			err = preflight.checkBoundedString(maxDescriptionBytes, "OSV description cap exceeded")
		case "aliases", "upstream", "related":
			_, err = preflight.scanBoundedStringArray(true, maxReferences, "OSV identity-reference cap exceeded", maxEvidenceBytes, "OSV identity-reference component cap exceeded")
		case "severity":
			_, err = preflight.scanCappedArray(true, maxReferences, "OSV severity cap exceeded", preflight.scanOSVSeverity)
		case "references":
			_, err = preflight.scanCappedArray(true, maxReferences, "OSV reference cap exceeded", preflight.scanOSVReference)
		case "published", "modified", "withdrawn":
			err = preflight.checkBoundedString(maxEvidenceBytes, "OSV timestamp component cap exceeded")
		case "affected":
			_, err = preflight.scanCappedArray(true, preflight.limits.assertions, "assertion cap exceeded", preflight.scanOSVAffected)
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return "", err
		}
	}
	if err := preflight.finishContainer('}'); err != nil {
		return "", err
	}
	return id, nil
}

func (preflight *structuralPreflight) scanOSVAffected() error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, osvAffectedFields)
		if err != nil {
			return err
		}
		switch field {
		case "package":
			err = preflight.scanOSVPackage()
		case "ranges":
			_, err = preflight.scanCappedArray(true, maxOSVRangeEntries, "OSV range cap exceeded", preflight.scanOSVRange)
		case "versions":
			_, err = preflight.scanLogicalProductArray()
		case "ecosystem_specific":
			err = preflight.scanOSVEcosystemSpecific()
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanOSVPackage() error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, osvPackageFields)
		if err != nil {
			return err
		}
		if field == "" {
			err = preflight.skipValue()
		} else {
			err = preflight.checkBoundedString(maxPURLBytes, "OSV product component cap exceeded")
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanOSVRange() error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, osvRangeFields)
		if err != nil {
			return err
		}
		switch field {
		case "events":
			_, err = preflight.scanCappedArray(true, maxOSVRangeEvents, "OSV range event cap exceeded", preflight.scanOSVEvent)
		case "type":
			err = preflight.checkBoundedString(maxEvidenceBytes, "OSV range component cap exceeded")
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanOSVEvent() error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	fields := 0
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		if fields >= maxOSVEventFields {
			return newDiagnostic("OSV range event field cap exceeded")
		}
		fields++
		if _, err := preflight.nextFieldNameBytes(); err != nil {
			return err
		}
		if err := preflight.checkBoundedString(maxPURLBytes, "OSV product component cap exceeded"); err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanOSVEcosystemSpecific() error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, osvEcosystemFields)
		if err != nil {
			return err
		}
		if field == "binaries" {
			_, err = preflight.scanCappedArray(true, preflight.limits.logicalProducts, "logical product cap exceeded", func() error {
				if err := preflight.reserveLogicalProduct(); err != nil {
					return err
				}
				return preflight.scanOSVBinary()
			})
		} else {
			err = preflight.skipValue()
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanOSVBinary() error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, osvBinaryFields)
		if err != nil {
			return err
		}
		if field == "" {
			err = preflight.skipValue()
		} else {
			err = preflight.checkBoundedString(maxPURLBytes, "OSV product component cap exceeded")
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanOSVSeverity() error {
	return preflight.scanBoundedStringObject(osvSeverityFields, maxEvidenceBytes, "OSV severity component cap exceeded")
}

func (preflight *structuralPreflight) scanOSVReference() error {
	return preflight.scanBoundedStringObject(osvReferenceFields, maxEvidenceBytes, "OSV reference component cap exceeded")
}

func (preflight *structuralPreflight) scanBoundedStringObject(fields string, limit int, capError string) error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, fields)
		if err != nil {
			return err
		}
		if field == "" {
			err = preflight.skipValue()
		} else {
			err = preflight.checkBoundedString(limit, capError)
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanLogicalProductArray() (int64, error) {
	return preflight.scanCappedArray(true, preflight.limits.logicalProducts, "logical product cap exceeded", func() error {
		if err := preflight.reserveLogicalProduct(); err != nil {
			return err
		}
		return preflight.checkBoundedString(maxPURLBytes, "OSV product component cap exceeded")
	})
}

func (preflight *structuralPreflight) scanVEXDocument(cve string) (vexStructure, error) {
	var structure vexStructure
	started, err := preflight.startContainer('{', false)
	if err != nil || !started {
		return structure, err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return vexStructure{}, err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return vexStructure{}, err
		}
		field, err := canonicalFieldBytes(rawField, vexDocumentFields)
		if err != nil {
			return vexStructure{}, err
		}
		switch field {
		case vexContextField, vexIDField, vexAuthorField, vexTimestampField, vexLastUpdatedField, vexVersionField:
			err = preflight.scanVEXMetadataField(&structure.top, field)
		case "metadata":
			structure.metadataPresent = true
			structure.metadata, err = preflight.scanVEXMetadata()
		case "statements":
			structure.statementsPresent = true
			structure.statementCount, err = preflight.scanCappedArray(false, preflight.limits.assertions, "assertion cap exceeded", func() error {
				return preflight.scanVEXStatement(cve)
			})
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return vexStructure{}, err
		}
	}
	if err := preflight.finishContainer('}'); err != nil {
		return vexStructure{}, err
	}
	if !structure.statementsPresent {
		return vexStructure{}, newDiagnostic("VEX statements missing")
	}
	if structure.statementCount == 0 {
		if err := validateStructuralVEXTombstone(structure, cve); err != nil {
			return vexStructure{}, err
		}
	}
	return structure, nil
}

func (preflight *structuralPreflight) scanVEXStatement(cve string) error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	vulnerabilityName := ""
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, vexStatementFields)
		if err != nil {
			return err
		}
		switch field {
		case "vulnerability":
			vulnerabilityName, err = preflight.scanVEXVulnerability()
		case "products":
			err = preflight.scanVEXProducts(0)
		case vexVersionField:
			_, err = preflight.readNullableInt64()
		case vexTimestampField, vexLastUpdatedField, "action_statement_timestamp", "status", "justification", "status_notes", "action_statement", "impact_statement":
			err = preflight.checkBoundedString(maxEvidenceBytes, "VEX statement component cap exceeded")
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return err
		}
	}
	if err := preflight.finishContainer('}'); err != nil {
		return err
	}
	if vulnerabilityName != cve {
		return newDiagnostic("VEX identity mismatch")
	}
	return nil
}

func (preflight *structuralPreflight) scanVEXVulnerability() (string, error) {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return "", err
	}
	name := ""
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return "", err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return "", err
		}
		field, err := canonicalFieldBytes(rawField, vexVulnerabilityFields)
		if err != nil {
			return "", err
		}
		switch field {
		case "name":
			name, err = preflight.readBoundedString(maxEvidenceBytes, "VEX vulnerability component cap exceeded")
		case vexIDField:
			err = preflight.checkBoundedString(maxEvidenceBytes, "VEX vulnerability component cap exceeded")
		case "description":
			err = preflight.checkBoundedString(maxDescriptionBytes, "VEX vulnerability description cap exceeded")
		case "aliases":
			_, err = preflight.scanBoundedStringArray(true, maxReferences, "too many vulnerability aliases", maxEvidenceBytes, "VEX vulnerability alias component cap exceeded")
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return "", err
		}
	}
	if err := preflight.finishContainer('}'); err != nil {
		return "", err
	}
	return name, nil
}

func (preflight *structuralPreflight) scanVEXProducts(depth int) error {
	started, err := preflight.startContainer('[', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore(']')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		if depth > maxProductDepth {
			return newDiagnostic("VEX product nesting cap exceeded")
		}
		if err := preflight.reserveLogicalProduct(); err != nil {
			return err
		}
		if err := preflight.scanVEXProduct(depth); err != nil {
			return err
		}
	}
	return preflight.finishContainer(']')
}

func (preflight *structuralPreflight) scanVEXProduct(depth int) error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, vexProductFields)
		if err != nil {
			return err
		}
		switch field {
		case "subcomponents":
			err = preflight.scanVEXProducts(depth + 1)
		case vexIDField:
			err = preflight.checkBoundedString(maxEvidenceBytes, "VEX product component cap exceeded")
		case "identifiers":
			err = preflight.scanVEXIdentifiers()
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanVEXIdentifiers() error {
	started, err := preflight.startContainer('{', true)
	if err != nil || !started {
		return err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return err
		}
		field, err := canonicalFieldBytes(rawField, vexIdentifierFields)
		if err != nil {
			return err
		}
		if field == "purl" {
			err = preflight.checkBoundedString(maxPURLBytes, "VEX product component cap exceeded")
		} else {
			err = preflight.skipValue()
		}
		if err != nil {
			return err
		}
	}
	return preflight.finishContainer('}')
}

func (preflight *structuralPreflight) scanVEXMetadata() (vexMetadataFields, error) {
	var fields vexMetadataFields
	started, err := preflight.startContainer('{', false)
	if err != nil || !started {
		return fields, err
	}
	for {
		more, err := preflight.hasMore('}')
		if err != nil {
			return vexMetadataFields{}, err
		}
		if !more {
			break
		}
		rawField, err := preflight.nextFieldNameBytes()
		if err != nil {
			return vexMetadataFields{}, err
		}
		field, err := canonicalFieldBytes(rawField, vexMetadataFieldNames)
		if err != nil {
			return vexMetadataFields{}, err
		}
		switch field {
		case vexContextField, vexIDField, vexAuthorField, vexTimestampField, vexLastUpdatedField, vexVersionField:
			err = preflight.scanVEXMetadataField(&fields, field)
		default:
			err = preflight.skipValue()
		}
		if err != nil {
			return vexMetadataFields{}, err
		}
	}
	if err := preflight.finishContainer('}'); err != nil {
		return vexMetadataFields{}, err
	}
	return fields, nil
}

func (preflight *structuralPreflight) scanVEXMetadataField(fields *vexMetadataFields, field string) error {
	if field == vexVersionField {
		value, err := preflight.readNullableInt64()
		if err != nil {
			return err
		}
		fields.version, fields.versionPresent = value, true
		return nil
	}
	value, err := preflight.readBoundedString(maxEvidenceBytes, "VEX metadata component cap exceeded")
	if err != nil {
		return err
	}
	switch field {
	case "@context":
		fields.context, fields.contextPresent = value, true
	case vexIDField:
		fields.id, fields.idPresent = value, true
	case vexAuthorField:
		fields.author, fields.authorPresent = value, true
	case vexTimestampField:
		fields.timestamp, fields.timestampSet = value, true
	case vexLastUpdatedField:
		fields.lastUpdated, fields.lastUpdatedSet = value, true
	}
	return nil
}

func (preflight *structuralPreflight) readBoundedStringBytes(limit int, capError string) ([]byte, error) {
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) {
		return nil, io.ErrUnexpectedEOF
	}
	c := preflight.raw[preflight.pos]
	if c == 'n' {
		if err := preflight.consumeNull(); err != nil {
			return nil, err
		}
		return nil, nil
	}
	if c != '"' {
		return nil, newDiagnostic("invalid JSON string")
	}
	value, err := preflight.scanStringBytes()
	if err != nil {
		return nil, err
	}
	if limit < 0 || len(value) > limit {
		return nil, newDiagnostic(capError)
	}
	return value, nil
}

func (preflight *structuralPreflight) checkBoundedString(limit int, capError string) error {
	_, err := preflight.readBoundedStringBytes(limit, capError)
	return err
}

func (preflight *structuralPreflight) readBoundedString(limit int, capError string) (string, error) {
	value, err := preflight.readBoundedStringBytes(limit, capError)
	if err != nil || len(value) == 0 {
		return "", err
	}
	return string(value), nil
}

func (preflight *structuralPreflight) readNullableInt64() (int64, error) {
	preflight.skipWhitespace()
	if preflight.pos >= len(preflight.raw) {
		return 0, io.ErrUnexpectedEOF
	}
	c := preflight.raw[preflight.pos]
	if c == 'n' {
		if err := preflight.consumeNull(); err != nil {
			return 0, err
		}
		return 0, nil
	}
	if c != '-' && (c < '0' || c > '9') {
		return 0, newDiagnostic("invalid JSON integer")
	}
	number, err := preflight.scanNumberBytes()
	if err != nil {
		return 0, err
	}
	if len(number) > maxJSONIntegerBytes {
		return 0, newDiagnostic("JSON integer component cap exceeded")
	}
	value, err := strconv.ParseInt(string(number), 10, 64)
	if err != nil {
		return 0, newDiagnostic("invalid JSON integer")
	}
	return value, nil
}

func mergedVEXMetadata(structure vexStructure) (vexMetadataFields, error) {
	if !structure.metadataPresent {
		return structure.top, nil
	}
	checks := []struct {
		field           string
		topPresent      bool
		topValue        string
		metadataValue   string
		metadataPresent bool
	}{
		{"@context", structure.top.contextPresent, structure.top.context, structure.metadata.context, structure.metadata.contextPresent},
		{vexIDField, structure.top.idPresent, structure.top.id, structure.metadata.id, structure.metadata.idPresent},
		{vexAuthorField, structure.top.authorPresent, structure.top.author, structure.metadata.author, structure.metadata.authorPresent},
		{vexTimestampField, structure.top.timestampSet, structure.top.timestamp, structure.metadata.timestamp, structure.metadata.timestampSet},
		{vexLastUpdatedField, structure.top.lastUpdatedSet, structure.top.lastUpdated, structure.metadata.lastUpdated, structure.metadata.lastUpdatedSet},
	}
	for _, check := range checks {
		if check.topPresent && (!check.metadataPresent || check.topValue != check.metadataValue) {
			return vexMetadataFields{}, diagnosticf("conflicting VEX document metadata %s", check.field)
		}
	}
	if structure.top.versionPresent && (!structure.metadata.versionPresent || structure.top.version != structure.metadata.version) {
		return vexMetadataFields{}, newDiagnostic("conflicting VEX document metadata version")
	}
	return structure.metadata, nil
}

func validateStructuralVEXTombstone(structure vexStructure, cve string) error {
	metadata, err := mergedVEXMetadata(structure)
	if err != nil {
		return err
	}
	if metadata.context != canonicalTombstoneContext || metadata.id == "" || metadata.author != canonicalAuthor || metadata.version <= 0 || !validTimestamp(metadata.timestamp) {
		return newDiagnostic("invalid Canonical empty-statements tombstone metadata")
	}
	if metadata.lastUpdatedSet && !validTimestamp(metadata.lastUpdated) {
		return newDiagnostic("invalid Canonical tombstone last_updated")
	}
	for _, embedded := range cveInID.FindAllString(metadata.id, -1) {
		if embedded != cve {
			return newDiagnostic("canonical tombstone identity mismatch")
		}
	}
	return nil
}
