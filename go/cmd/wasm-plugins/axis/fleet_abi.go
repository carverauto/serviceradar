package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const (
	hostErrCodeOK       int32 = 0
	hostErrCodeInvalid  int32 = -1
	hostErrCodeDenied   int32 = -2
	hostErrCodeTooLarge int32 = -3
	hostErrCodeNotFound int32 = -4
	hostErrCodeInternal int32 = -5
	hostErrCodeTimeout  int32 = -6

	axisCameraDescriptorSchemaV1 = "serviceradar.camera_descriptor.v1"

	axisDefaultTargetPageSize      = 100
	axisMaxTargetPageSize          = 500
	axisHTTPBatchMaxItems          = 128
	axisHTTPBatchDefaultConcur     = 32
	axisHTTPBatchMaxConcur         = 128
	axisInventoryBatchMaxItems     = 256
	axisTargetPageInitialBufBytes  = 512 * 1024
	axisHTTPBatchInitialBufBytes   = 1024 * 1024
	axisHostMaxBufferBytes         = 2 * 1024 * 1024
	axisTargetDeliveryPaginatedKey = "paginated"
)

var (
	errHostABIUnsupported      = errors.New("host abi capability unsupported")
	errPaginatedTargetsMissing = errors.New("paginated targets are unavailable without get_target_page")
)

type targetPageRequestPayload struct {
	Cursor    string `json:"cursor,omitempty"`
	Limit     int    `json:"limit,omitempty"`
	InputName string `json:"input_name,omitempty"`
}

type targetPageResponsePayload struct {
	Cursor     string            `json:"cursor"`
	Limit      int               `json:"limit"`
	Items      []pluginInputItem `json:"items"`
	NextCursor string            `json:"next_cursor"`
	Total      int               `json:"total"`
	HasMore    bool              `json:"has_more"`
}

type batchHTTPRequestItem struct {
	Method             string            `json:"method"`
	URL                string            `json:"url"`
	Headers            map[string]string `json:"headers,omitempty"`
	Body               string            `json:"body,omitempty"`
	BodyBase64         string            `json:"body_base64,omitempty"`
	ResponseMode       string            `json:"response_mode,omitempty"`
	TimeoutMS          int               `json:"timeout_ms,omitempty"`
	InsecureSkipVerify bool              `json:"insecure_skip_verify,omitempty"`
}

type batchHTTPRequestPayload struct {
	Requests       []batchHTTPRequestItem `json:"requests"`
	MaxConcurrency int                    `json:"max_concurrency,omitempty"`
}

type batchHTTPResponseWire struct {
	Status       int               `json:"status"`
	Headers      map[string]string `json:"headers,omitempty"`
	BodyBase64   string            `json:"body_base64"`
	BodyEncoding string            `json:"body_encoding,omitempty"`
}

type batchHTTPItemWire struct {
	OK        bool                   `json:"ok"`
	ErrorCode int32                  `json:"error_code,omitempty"`
	Error     string                 `json:"error,omitempty"`
	Response  *batchHTTPResponseWire `json:"response,omitempty"`
}

type batchHTTPResponseEnvelope struct {
	Results []batchHTTPItemWire `json:"results"`
}

type batchHTTPResult struct {
	OK        bool
	ErrorCode int32
	Error     string
	Response  *sdk.HTTPResponse
}

type inventoryBatchPayload struct {
	Schema            string             `json:"schema,omitempty"`
	ObservedAt        string             `json:"observed_at,omitempty"`
	CameraDescriptors []CameraDescriptor `json:"camera_descriptors"`
}

func isHostABIUnsupportedCode(code int32) bool {
	return code == hostErrCodeDenied || code == hostErrCodeNotFound
}

func clampTargetPageSize(size int) int {
	if size <= 0 {
		return axisDefaultTargetPageSize
	}
	if size > axisMaxTargetPageSize {
		return axisMaxTargetPageSize
	}
	return size
}

func clampHTTPBatchConcurrency(requested int) int {
	if requested <= 0 {
		return axisHTTPBatchDefaultConcur
	}
	if requested > axisHTTPBatchMaxConcur {
		return axisHTTPBatchMaxConcur
	}
	return requested
}

// fetchTargetPage calls env.get_target_page with a reusable guest buffer,
// growing the buffer up to axisHostMaxBufferBytes if the host returns -3.
func fetchTargetPage(
	cursor string,
	limit int,
	inputName string,
	buf []byte,
) (*targetPageResponsePayload, []byte, int32, error) {
	if len(buf) < axisTargetPageInitialBufBytes {
		buf = make([]byte, axisTargetPageInitialBufBytes)
	}

	req := targetPageRequestPayload{
		Cursor:    cursor,
		Limit:     clampTargetPageSize(limit),
		InputName: strings.TrimSpace(inputName),
	}
	reqBytes, err := json.Marshal(req)
	if err != nil {
		return nil, buf, hostErrCodeInvalid, err
	}

	for {
		n := callHostGetTargetPage(reqBytes, buf)
		if n == hostErrCodeTooLarge && len(buf) < axisHostMaxBufferBytes {
			nextSize := len(buf) * 2
			if nextSize > axisHostMaxBufferBytes {
				nextSize = axisHostMaxBufferBytes
			}
			buf = make([]byte, nextSize)
			continue
		}
		if n < 0 {
			if isHostABIUnsupportedCode(n) {
				return nil, buf, n, errHostABIUnsupported
			}
			return nil, buf, n, sdk.HostError{Code: n, Op: "get_target_page"}
		}
		if int(n) > len(buf) {
			return nil, buf, hostErrCodeTooLarge, sdk.HostError{Code: hostErrCodeTooLarge, Op: "get_target_page"}
		}

		var page targetPageResponsePayload
		if err := json.Unmarshal(buf[:n], &page); err != nil {
			return nil, buf, hostErrCodeInvalid, fmt.Errorf("decode get_target_page response: %w", err)
		}
		return &page, buf, hostErrCodeOK, nil
	}
}

// executeHTTPRequestBatch executes up to len(reqs) HTTP requests through
// env.http_request_batch, splitting automatically into host-bounded chunks
// (<= 128 items) and subdividing on hostErrCodeTooLarge (-3) so oversized
// aggregate responses never abort the sweep.
func executeHTTPRequestBatch(
	reqs []batchHTTPRequestItem,
	maxConcurrency int,
	buf []byte,
	cutoff *axisFleetBudget,
) ([]batchHTTPResult, []byte, int32, error) {
	if len(reqs) == 0 {
		return nil, buf, hostErrCodeOK, nil
	}
	if len(buf) < axisHTTPBatchInitialBufBytes {
		buf = make([]byte, axisHTTPBatchInitialBufBytes)
	}

	concurrency := clampHTTPBatchConcurrency(maxConcurrency)
	results := make([]batchHTTPResult, 0, len(reqs))

	for start := 0; start < len(reqs); start += axisHTTPBatchMaxItems {
		end := start + axisHTTPBatchMaxItems
		if end > len(reqs) {
			end = len(reqs)
		}
		chunkResults, nextBuf, code, err := executeHTTPRequestBatchChunk(reqs[start:end], concurrency, buf, cutoff)
		buf = nextBuf
		if err != nil {
			return nil, buf, code, err
		}
		results = append(results, chunkResults...)
	}

	return results, buf, hostErrCodeOK, nil
}

func executeHTTPRequestBatchChunk(
	reqs []batchHTTPRequestItem,
	concurrency int,
	buf []byte,
	cutoff *axisFleetBudget,
) ([]batchHTTPResult, []byte, int32, error) {
	payload := batchHTTPRequestPayload{
		Requests:       reqs,
		MaxConcurrency: concurrency,
	}
	reqBytes, err := json.Marshal(payload)
	if err != nil {
		return nil, buf, hostErrCodeInvalid, err
	}

	startTime := time.Now()
	for {
		if cutoff != nil {
			if !cutBatchTimeouts(reqs, concurrency, *cutoff) {
				return nil, buf, hostErrCodeTimeout, errAxisBatchCutoff
			}
			if reqBytes, err = json.Marshal(payload); err != nil {
				return nil, buf, hostErrCodeInvalid, err
			}
		}
		n := callHostHTTPRequestBatch(reqBytes, buf)
		if n == hostErrCodeTooLarge {
			if len(buf) < axisHostMaxBufferBytes {
				nextSize := len(buf) * 2
				if nextSize > axisHostMaxBufferBytes {
					nextSize = axisHostMaxBufferBytes
				}
				buf = make([]byte, nextSize)
				continue
			}
			if len(reqs) > 1 {
				mid := len(reqs) / 2
				left, b1, code, lErr := executeHTTPRequestBatchChunk(reqs[:mid], concurrency, buf, cutoff)
				buf = b1
				if lErr != nil {
					return nil, buf, code, lErr
				}
				right, b2, code, rErr := executeHTTPRequestBatchChunk(reqs[mid:], concurrency, buf, cutoff)
				buf = b2
				if rErr != nil {
					return nil, buf, code, rErr
				}
				return append(left, right...), buf, hostErrCodeOK, nil
			}
		}
		if n < 0 {
			if isHostABIUnsupportedCode(n) {
				return nil, buf, n, errHostABIUnsupported
			}
			return nil, buf, n, sdk.HostError{Code: n, Op: "http_request_batch"}
		}
		if int(n) > len(buf) {
			return nil, buf, hostErrCodeTooLarge, sdk.HostError{Code: hostErrCodeTooLarge, Op: "http_request_batch"}
		}

		var env batchHTTPResponseEnvelope
		if err := json.Unmarshal(buf[:n], &env); err != nil {
			return nil, buf, hostErrCodeInvalid, fmt.Errorf("decode http_request_batch response: %w", err)
		}
		if len(env.Results) != len(reqs) {
			return nil, buf, hostErrCodeInvalid, fmt.Errorf(
				"http_request_batch result count mismatch: got %d, want %d",
				len(env.Results),
				len(reqs),
			)
		}

		elapsed := time.Since(startTime)
		out := make([]batchHTTPResult, len(env.Results))
		for i, item := range env.Results {
			if !item.OK || item.Response == nil {
				out[i] = batchHTTPResult{
					OK:        false,
					ErrorCode: item.ErrorCode,
					Error:     strings.TrimSpace(item.Error),
				}
				continue
			}

			body, decErr := base64.StdEncoding.DecodeString(item.Response.BodyBase64)
			if decErr != nil {
				out[i] = batchHTTPResult{
					OK:        false,
					ErrorCode: hostErrCodeInvalid,
					Error:     "invalid base64 response body",
				}
				continue
			}

			out[i] = batchHTTPResult{
				OK: true,
				Response: &sdk.HTTPResponse{
					Status:   item.Response.Status,
					Headers:  item.Response.Headers,
					Body:     body,
					Duration: elapsed,
				},
			}
		}
		return out, buf, hostErrCodeOK, nil
	}
}

// emitCameraDescriptorBatch streams descriptors through env.emit_inventory_batch
// in host-bounded chunks (<= 256 descriptors and <= 2 MiB per call), in order.
// It returns how many leading descriptors the host admitted and in how many
// batches; on error, descriptors[admitted:] were not admitted.
func emitCameraDescriptorBatch(descriptors []CameraDescriptor) (int, int, int32, error) {
	reduced := make([]CameraDescriptor, len(descriptors))
	for i := range descriptors {
		reduced[i] = reduceDescriptorAddresses(descriptors[i])
	}

	admitted, batches := 0, 0
	for start := 0; start < len(reduced); start += axisInventoryBatchMaxItems {
		end := start + axisInventoryBatchMaxItems
		if end > len(reduced) {
			end = len(reduced)
		}
		chunkAdmitted, chunkBatches, code, err := emitCameraDescriptorChunk(reduced[start:end])
		admitted += chunkAdmitted
		batches += chunkBatches
		if err != nil {
			return admitted, batches, code, err
		}
	}
	return admitted, batches, hostErrCodeOK, nil
}

func emitCameraDescriptorChunk(descriptors []CameraDescriptor) (int, int, int32, error) {
	payload := inventoryBatchPayload{
		Schema:            axisCameraDescriptorSchemaV1,
		ObservedAt:        time.Now().UTC().Format(time.RFC3339Nano),
		CameraDescriptors: descriptors,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return 0, 0, hostErrCodeInvalid, err
	}

	code := hostErrCodeTooLarge
	if len(raw) <= axisHostMaxBufferBytes {
		code = callHostEmitInventoryBatch(raw)
	}
	if code == hostErrCodeTooLarge && len(descriptors) > 1 {
		mid := len(descriptors) / 2
		a1, b1, c1, err1 := emitCameraDescriptorChunk(descriptors[:mid])
		if err1 != nil {
			return a1, b1, c1, err1
		}
		a2, b2, c2, err2 := emitCameraDescriptorChunk(descriptors[mid:])
		return a1 + a2, b1 + b2, c2, err2
	}
	if code < 0 {
		if isHostABIUnsupportedCode(code) {
			return 0, 0, code, errHostABIUnsupported
		}
		return 0, 0, code, sdk.HostError{Code: code, Op: "emit_inventory_batch"}
	}
	return len(descriptors), 1, hostErrCodeOK, nil
}

var errAxisBatchCutoff = errors.New("http_request_batch: no time left before the cutoff")

// cutBatchTimeouts cuts every request's timeout to its share of what is left
// before cutoff across the rounds the host runs reqs in, so the host call ends
// by the cutoff. It is false once no whole millisecond is left.
func cutBatchTimeouts(reqs []batchHTTPRequestItem, concurrency int, cutoff axisFleetBudget) bool {
	rounds := (len(reqs) + concurrency - 1) / concurrency
	for i := range reqs {
		timeout, ok := cutoff.requestTimeout(time.Duration(reqs[i].TimeoutMS)*time.Millisecond, rounds)
		if !ok {
			return false
		}
		reqs[i].TimeoutMS = int(timeout.Milliseconds())
	}
	return true
}
