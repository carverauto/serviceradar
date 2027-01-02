package main

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const maxStoredConfigHTTPBufferBytes = uint32(maxStoredConfigEnvelopeBytes + 64)

var (
	sdkHTTPClient         = &sdk.HTTPClient{MaxResponseBytes: maxStoredConfigHTTPBufferBytes}
	errRunBudgetExhausted = errors.New("opentext_nom_run_budget_exhausted")
)

type HTTPRequest struct {
	Method             string
	URL                string
	Headers            map[string]string
	Body               []byte
	TimeoutMS          int
	InsecureSkipVerify bool
}

type HTTPResponse struct {
	Status  int
	Headers map[string]string
	Body    []byte
}

type HTTPDoer interface {
	Do(context.Context, HTTPRequest) (HTTPResponse, error)
}

type SDKHTTPDoer struct{}

func (SDKHTTPDoer) Do(ctx context.Context, request HTTPRequest) (HTTPResponse, error) {
	response, err := sdkHTTPClient.DoContext(ctx, sdk.HTTPRequest{
		Method:             request.Method,
		URL:                request.URL,
		Headers:            request.Headers,
		Body:               request.Body,
		ResponseMode:       sdk.ResponseModeStatusBody,
		TimeoutMS:          request.TimeoutMS,
		InsecureSkipVerify: request.InsecureSkipVerify,
	})
	if err != nil {
		return HTTPResponse{}, err
	}
	return HTTPResponse{
		Status:  response.Status,
		Headers: response.Headers,
		Body:    response.Body,
	}, nil
}

func (c *Collector) doWithRetryUntil(
	ctx context.Context,
	cfg Config,
	request HTTPRequest,
	deadline time.Time,
) (HTTPResponse, error) {
	request.InsecureSkipVerify = cfg.InsecureSkipVerify
	for attempt := 0; attempt <= cfg.MaxRetries; attempt++ {
		attemptReq := request
		if !deadline.IsZero() {
			remaining := deadline.Sub(c.now())
			if remaining <= 0 {
				return HTTPResponse{}, errRunBudgetExhausted
			}
			remainingMS := int(remaining / time.Millisecond)
			if remainingMS < 1 {
				return HTTPResponse{}, errRunBudgetExhausted
			}
			if attemptReq.TimeoutMS <= 0 || remainingMS < attemptReq.TimeoutMS {
				attemptReq.TimeoutMS = remainingMS
			}
		}

		response, err := c.HTTP.Do(ctx, attemptReq)
		if err == nil && response.Status != http.StatusTooManyRequests && response.Status < 500 {
			return response, nil
		}
		if attempt == cfg.MaxRetries {
			return HTTPResponse{}, runError("opentext_nom_upstream_unavailable")
		}
		delay := time.Duration(1<<attempt) * 100 * time.Millisecond
		if !deadline.IsZero() && deadline.Sub(c.now()) <= delay {
			return HTTPResponse{}, errRunBudgetExhausted
		}
		if err := c.sleep(ctx, delay); err != nil {
			return HTTPResponse{}, runError("opentext_nom_request_canceled")
		}
		if !deadline.IsZero() && deadline.Sub(c.now()) <= 0 {
			return HTTPResponse{}, errRunBudgetExhausted
		}
	}
	return HTTPResponse{}, runError("opentext_nom_upstream_unavailable")
}

type sleepFunc func(context.Context, time.Duration) error

// sleepWithContext must not use timers or select: the Wasm build runs under
// TinyGo -scheduler=none, where time.NewTimer panics. time.Sleep blocks on the
// WASI clock directly, so honor the context before and after instead.
func sleepWithContext(ctx context.Context, delay time.Duration) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if deadline, ok := ctx.Deadline(); ok {
		if remaining := time.Until(deadline); remaining < delay {
			delay = remaining
		}
	}
	if delay > 0 {
		time.Sleep(delay)
	}
	return ctx.Err()
}
