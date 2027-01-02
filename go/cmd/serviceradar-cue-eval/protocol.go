package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// DefaultMaxPayloadBytes is the default 8 MiB single-frame limit.
	DefaultMaxPayloadBytes uint32 = 8 * 1024 * 1024
	// HardMaxPayloadBytes is the 16 MiB upper bound on --max-payload-bytes.
	HardMaxPayloadBytes uint32 = 16 * 1024 * 1024

	// DefaultTimeoutMS is the default per-request evaluation timeout.
	DefaultTimeoutMS = 5000
	// MinTimeoutMS is the lower clamp for request timeouts.
	MinTimeoutMS = 100
	// MaxTimeoutMS is the upper clamp for request timeouts.
	MaxTimeoutMS = 30000

	maxDiagnosticLen = 2048
)

const (
	ErrCodeEvalTimeout     = "cue_eval_timeout"
	ErrCodeImportForbidden = "cue_import_forbidden"
	ErrCodePayloadTooLarge = "cue_payload_too_large"
	ErrCodeSyntaxError     = "cue_syntax_error"
	ErrCodeEvalError       = "cue_eval_error"
	ErrCodeInvalidRequest  = "cue_invalid_request"
	ErrCodeMethodUnknown   = "cue_method_unknown"
)

// Request is the JSON envelope read from a length-prefixed stdin frame.
type Request struct {
	ID        string          `json:"id"`
	Method    string          `json:"method"`
	TimeoutMS int             `json:"timeout_ms"`
	Params    json.RawMessage `json:"params"`
}

// Response is the JSON envelope written as a length-prefixed stdout frame.
type Response struct {
	ID      string        `json:"id"`
	OK      bool          `json:"ok"`
	Result  any           `json:"result,omitempty"`
	Error   *ErrorPayload `json:"error,omitempty"`
	Metrics *Metrics      `json:"metrics,omitempty"`
}

// ErrorPayload describes a structured evaluation or protocol failure.
type ErrorPayload struct {
	Code    string         `json:"code"`
	Message string         `json:"message"`
	Details map[string]any `json:"details,omitempty"`
}

// Metrics holds bounded execution counters for a single request.
type Metrics struct {
	DurationUS int64 `json:"duration_us"`
	EvalCount  int64 `json:"eval_count"`
}

type codedError struct {
	code    string
	message string
	details map[string]any
	fatal   bool
}

func (e *codedError) Error() string {
	return e.code + ": " + e.message
}

func newCodedError(code, message string, details map[string]any) *codedError {
	return &codedError{
		code:    code,
		message: boundDiagnostic(message),
		details: details,
	}
}

func errorResponse(id, code, message string, details map[string]any) Response {
	return Response{
		ID: id,
		OK: false,
		Error: &ErrorPayload{
			Code:    code,
			Message: boundDiagnostic(message),
			Details: details,
		},
	}
}

func boundDiagnostic(msg string) string {
	msg = strings.TrimSpace(msg)
	if len(msg) <= maxDiagnosticLen {
		return msg
	}
	cut := maxDiagnosticLen - 3
	for cut > 0 && !utf8.RuneStart(msg[cut]) {
		cut--
	}
	return msg[:cut] + "..."
}

func clampTimeoutMS(requested int) int {
	if requested <= 0 {
		return DefaultTimeoutMS
	}
	if requested < MinTimeoutMS {
		return MinTimeoutMS
	}
	if requested > MaxTimeoutMS {
		return MaxTimeoutMS
	}
	return requested
}

// readFrame reads a single 4-byte unsigned big-endian length-prefixed frame.
func readFrame(r io.Reader, maxBytes uint32) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n == 0 {
		return nil, &codedError{
			code:    ErrCodeInvalidRequest,
			message: "empty request frame",
		}
	}
	if n > maxBytes {
		return nil, &codedError{
			code:    ErrCodePayloadTooLarge,
			message: fmt.Sprintf("frame size %d exceeds max %d bytes", n, maxBytes),
			details: map[string]any{"frame_bytes": n, "max_bytes": maxBytes},
			fatal:   true,
		}
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return buf, nil
}

// writeFrame writes a single 4-byte unsigned big-endian length-prefixed JSON frame.
func writeFrame(w io.Writer, resp Response, maxBytes uint32) error {
	payload, err := json.Marshal(resp)
	if err != nil {
		fallback, _ := json.Marshal(errorResponse(resp.ID, ErrCodeEvalError, "failed to encode response", nil))
		payload = fallback
	}
	if uint64(len(payload)) > uint64(maxBytes) {
		oversize := errorResponse(
			resp.ID,
			ErrCodePayloadTooLarge,
			fmt.Sprintf("response size %d exceeds max %d bytes", len(payload), maxBytes),
			map[string]any{"response_bytes": len(payload), "max_bytes": maxBytes},
		)
		payload, _ = json.Marshal(oversize)
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err = w.Write(payload)
	return err
}

func isCodedError(err error) (*codedError, bool) {
	var ce *codedError
	if errors.As(err, &ce) {
		return ce, true
	}
	return nil, false
}

func decodeParams(raw json.RawMessage, dst any) error {
	if len(raw) == 0 {
		return newCodedError(ErrCodeInvalidRequest, "params is required", nil)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(dst); err != nil {
		return newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("invalid params JSON: %v", err), nil)
	}
	return nil
}

func normalizeMapPair(a, b map[string]any) (map[string]any, map[string]any, error) {
	na, err := normalizeJSONMap(a)
	if err != nil {
		return nil, nil, err
	}
	nb, err := normalizeJSONMap(b)
	if err != nil {
		return nil, nil, err
	}
	return na, nb, nil
}

func normalizeJSONMap(m map[string]any) (map[string]any, error) {
	if m == nil {
		return map[string]any{}, nil
	}
	out := make(map[string]any, len(m))
	for k, v := range m {
		norm, err := normalizeJSONValue(v)
		if err != nil {
			return nil, err
		}
		out[k] = norm
	}
	return out, nil
}

func normalizeJSONValue(v any) (any, error) {
	switch tv := v.(type) {
	case json.Number:
		s := tv.String()
		if !strings.ContainsAny(s, ".eE") {
			if i, err := strconv.ParseInt(s, 10, 64); err == nil {
				return i, nil
			}
			if u, err := strconv.ParseUint(s, 10, 64); err == nil {
				return u, nil
			}
			if bi, ok := new(big.Int).SetString(s, 10); ok {
				return bi, nil
			}
			return nil, newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("invalid JSON integer %q", s), nil)
		}
		f, err := strconv.ParseFloat(s, 64)
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return nil, newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("JSON number %q out of range or invalid", s), nil)
		}
		if !strings.ContainsRune(s, '.') && math.Trunc(f) == f && f >= math.MinInt64 && f <= float64(math.MaxInt64) {
			if bf, _, bErr := big.ParseFloat(s, 10, 256, big.ToNearestEven); bErr == nil && bf.IsInt() {
				if i64, acc := bf.Int64(); acc == big.Exact {
					return i64, nil
				}
			}
		}
		return f, nil
	case map[string]any:
		return normalizeJSONMap(tv)
	case []any:
		out := make([]any, len(tv))
		for i, item := range tv {
			norm, err := normalizeJSONValue(item)
			if err != nil {
				return nil, err
			}
			out[i] = norm
		}
		return out, nil
	default:
		return v, nil
	}
}
