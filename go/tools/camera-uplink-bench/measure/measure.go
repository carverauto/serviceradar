// Package measure drives one run: it reads the idle components, starts the load,
// waits for it to settle and reads the counts at both ends of the window.
package measure

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strconv"
	"time"

	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/meter"
	"github.com/carverauto/serviceradar/go/tools/camera-uplink-bench/verdict"
)

const (
	requestTimeout = 30 * time.Second
	retryInterval  = time.Second
	clockProbes    = 9
	memorySamples  = 20
)

var (
	errStatus  = errors.New("unexpected answer")
	errBuckets = errors.New("component uses other delay buckets")
)

// Plan is one measurement.
type Plan struct {
	Run verdict.Run
	// Driver is the component that starts the load: the generator or the agent.
	// Source makes the frames; it is the driver unless cameras come from RTSP.
	Driver, Source, Gateway, Receiver string
	// Settle comes before the idle reading, Warmup before the window.
	Settle, Warmup, Window time.Duration
}

// Measure runs the plan. It waits for the components until ctx ends.
func Measure(ctx context.Context, plan *Plan) (*verdict.Evidence, error) {
	for _, address := range []string{plan.Driver, plan.Source, plan.Gateway, plan.Receiver} {
		if err := waitFor(ctx, address); err != nil {
			return nil, err
		}
	}
	evidence := &verdict.Evidence{Run: plan.Run}
	var err error
	if err = wait(ctx, plan.Settle); err != nil {
		return nil, err
	}
	if evidence.Idle, err = sample(ctx, plan); err != nil {
		return nil, fmt.Errorf("idle reading: %w", err)
	}
	if err = start(ctx, plan.Driver); err != nil {
		return nil, err
	}
	if err = wait(ctx, plan.Warmup); err != nil {
		return nil, err
	}
	if evidence.Before, err = sample(ctx, plan); err != nil {
		return nil, fmt.Errorf("reading before the window: %w", err)
	}
	for range memorySamples {
		if err = wait(ctx, plan.Window/memorySamples); err != nil {
			return nil, err
		}
		if evidence.After, err = sample(ctx, plan); err != nil {
			return nil, fmt.Errorf("reading during the window: %w", err)
		}
		evidence.GatewayMemoryMax = max(evidence.GatewayMemoryMax, evidence.After.Gateway.MemoryBytes)
		evidence.DriverMemoryMax = max(evidence.DriverMemoryMax, evidence.After.Driver.MemoryBytes)
	}
	evidence.ClockError, err = clockError(ctx, plan.Source, plan.Receiver)
	return evidence, err
}

func wait(ctx context.Context, duration time.Duration) error {
	timer := time.NewTimer(duration)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

func waitFor(ctx context.Context, address string) error {
	if address == "" {
		return nil
	}
	for {
		_, _, err := readClock(ctx, address)
		if err == nil {
			return nil
		}
		if waited := wait(ctx, retryInterval); waited != nil {
			return errors.Join(waited, err)
		}
	}
}

// sample reads the receiver last, so that the driver's frames had time to arrive.
func sample(ctx context.Context, plan *Plan) (verdict.Sample, error) {
	var result verdict.Sample
	for _, component := range []struct {
		address string
		into    *meter.Snapshot
	}{
		{plan.Driver, &result.Driver},
		{plan.Gateway, &result.Gateway},
		{plan.Receiver, &result.Receiver},
	} {
		if component.address == "" {
			continue
		}
		if err := getJSON(ctx, component.address+"/stats", component.into); err != nil {
			return result, err
		}
		if err := sameBuckets(component.into); err != nil {
			return result, fmt.Errorf("%s: %w", component.address, err)
		}
	}
	return result, nil
}

func sameBuckets(snapshot *meter.Snapshot) error {
	bounds := meter.BucketBounds()
	same := slices.EqualFunc(snapshot.DelayBoundsMs, bounds[:], func(milliseconds int64, bound time.Duration) bool {
		return milliseconds == bound.Milliseconds()
	})
	if !same {
		return errBuckets
	}
	return nil
}

func start(ctx context.Context, driver string) error {
	response, err := request(ctx, http.MethodPost, driver+"/start")
	if err != nil {
		return err
	}
	defer func() { _ = response.Body.Close() }()
	if response.StatusCode != http.StatusAccepted {
		return fmt.Errorf("start the load: %w: %s", errStatus, response.Status)
	}
	return nil
}

func getJSON(ctx context.Context, address string, into any) error {
	response, err := request(ctx, http.MethodGet, address)
	if err != nil {
		return err
	}
	defer func() { _ = response.Body.Close() }()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: %w: %s", address, errStatus, response.Status)
	}
	return json.NewDecoder(response.Body).Decode(into)
}

func request(ctx context.Context, method, address string) (*http.Response, error) {
	client := http.Client{Timeout: requestTimeout}
	r, err := http.NewRequestWithContext(ctx, method, address, http.NoBody)
	if err != nil {
		return nil, err
	}
	return client.Do(r)
}

// clockError bounds how far apart the clocks of two components are.
func clockError(ctx context.Context, a, b string) (time.Duration, error) {
	offsetA, doubtA, err := bestClock(ctx, a)
	if err != nil {
		return 0, err
	}
	offsetB, doubtB, err := bestClock(ctx, b)
	if err != nil {
		return 0, err
	}
	return (offsetA - offsetB).Abs() + doubtA + doubtB, nil
}

func bestClock(ctx context.Context, address string) (offset, doubt time.Duration, err error) {
	for probe := range clockProbes {
		nextOffset, nextDoubt, err := readClock(ctx, address)
		if err != nil {
			return 0, 0, err
		}
		if probe == 0 || nextDoubt < doubt {
			offset, doubt = nextOffset, nextDoubt
		}
	}
	return offset, doubt, nil
}

// readClock compares a component's clock with this one's, as exactly as half the
// round trip allows.
func readClock(ctx context.Context, address string) (offset, doubt time.Duration, err error) {
	sent := time.Now()
	response, err := request(ctx, http.MethodGet, address+"/clock")
	if err != nil {
		return 0, 0, err
	}
	defer func() { _ = response.Body.Close() }()
	var text [32]byte
	count, _ := response.Body.Read(text[:])
	doubt = time.Since(sent) / 2
	micros, err := strconv.ParseInt(string(text[:count]), 10, 64)
	if err != nil {
		return 0, 0, fmt.Errorf("%s/clock: %w", address, err)
	}
	return time.UnixMicro(micros).Sub(sent.Add(doubt)), doubt, nil
}
