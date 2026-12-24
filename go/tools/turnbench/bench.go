package main

import (
	"context"
	"encoding/binary"
	"errors"
	"math/rand/v2"
	"sync"
	"sync/atomic"
	"time"
)

const (
	// headerBytes is the step number and the send time in each payload.
	headerBytes = 12
	// drainTime lets packets of a finished step arrive.
	drainTime = 1500 * time.Millisecond
)

// bench holds the running viewers. Steps only add viewers.
type bench struct {
	opts    options
	viewers []*viewer
	started time.Time
	phase   time.Duration

	mu      sync.RWMutex
	steps   map[uint32]*counters
	current atomic.Uint32
}

func newBench(opts options) *bench {
	b := &bench{opts: opts, started: time.Now(), steps: make(map[uint32]*counters)}
	b.nextStep()

	return b
}

func (b *bench) nextStep() *counters {
	b.mu.Lock()
	defer b.mu.Unlock()

	id := b.current.Load() + 1
	step := &counters{}
	b.steps[id] = step
	b.current.Store(id)

	return step
}

func (b *bench) stepCounters(id uint32) *counters {
	b.mu.RLock()
	defer b.mu.RUnlock()

	return b.steps[id]
}

// received is called for every payload that reached a browser.
func (b *bench) received(payload []byte) {
	now := time.Since(b.started)

	if len(payload) < headerBytes {
		return
	}

	if step := b.stepCounters(binary.BigEndian.Uint32(payload)); step != nil {
		step.received.Add(1)
		step.delay.add(now - time.Duration(binary.BigEndian.Uint64(payload[4:])))
	}
}

func (b *bench) step(ctx context.Context, count int) (result, error) {
	for len(b.viewers) < count {
		if len(b.viewers)%b.opts.group == 0 {
			b.phase = rand.N(time.Second)
		}

		v, err := b.newViewer(ctx, len(b.viewers))
		if err != nil {
			return result{}, err
		}

		b.viewers = append(b.viewers, v)

		go v.play(b.phase)
	}

	if err := pause(ctx, b.opts.settle); err != nil {
		return result{}, err
	}

	before, err := observe(ctx, b.opts.statusURL)
	if err != nil {
		return result{}, err
	}

	begin := time.Now()
	measured := b.nextStep()

	if err := pause(ctx, b.opts.duration); err != nil {
		return result{}, err
	}

	b.nextStep()

	seconds := time.Since(begin).Seconds()

	if err := pause(ctx, drainTime); err != nil {
		return result{}, err
	}

	after, err := observe(ctx, b.opts.statusURL)
	if err != nil {
		return result{}, err
	}

	return b.summarize(count, measured, before, after, seconds), nil
}

func (b *bench) summarize(viewers int, step *counters, before, after observation, seconds float64) result {
	observed := seconds + drainTime.Seconds()
	node := max(1, after.node-before.node)

	return result{
		Label: b.opts.label, Viewers: viewers, Paced: b.opts.pace, ViewersPerCamera: b.opts.group,
		PacketsPerSecond: round(float64(step.sent.Load())/seconds, 0),
		MegabitPerSecond: round(float64(step.received.Load())*float64(b.opts.size)*8/seconds/1e6, 0),
		LossPercent:      step.lossPercent(),
		DelayP50:         step.delay.quantile(0.5), DelayP99: step.delay.quantile(0.99),
		SendErrors:       step.sendErrors.Load(),
		ClientDrops:      after.relay.ClientUDP.ReceiveDrops - before.relay.ClientUDP.ReceiveDrops,
		RelayDrops:       after.relay.RelayUDP.ReceiveDrops - before.relay.RelayUDP.ReceiveDrops,
		LoaderDrops:      after.loaderDrops - before.loaderDrops,
		RelayCPUs:        round(float64(after.relay.CPU.UsageUsec-before.relay.CPU.UsageUsec)/1e6/observed, 2),
		ThrottledPeriods: after.relay.CPU.ThrottledPeriods - before.relay.CPU.ThrottledPeriods,
		ReceiveBuffer:    after.relay.RelayUDP.ReceiveBuffer.Granted,
		NodeBusyPercent:  round(100*(after.busy-before.busy)/node, 1),
		NodeStealPercent: round(100*(after.steal-before.steal)/node, 1),
	}
}

func (b *bench) close() {
	var wg sync.WaitGroup

	for _, v := range b.viewers {
		wg.Go(v.close)
	}

	wg.Wait()
}

func pause(ctx context.Context, d time.Duration) error {
	select {
	case <-time.After(d):
		return nil
	case <-ctx.Done():
		return errors.Join(errStopped, ctx.Err())
	}
}
