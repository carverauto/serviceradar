package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

var (
	errStateDirRequired = errors.New("persistent state directory required")
	errSpoolFull        = errors.New("webhook spool full")
	errRelayCapacity    = errors.New("delivery exceeds relay capacity")
)

var _ addon.RecordRelaySource = (*receiver)(nil)

// A small bounded queue for low-volume deployments. The sequence and payloads
// advance in the same fsynced rename, including when the last frame is acked.
type snapshot struct {
	Last    uint64
	Pending []json.RawMessage
}

type spool struct {
	mu    sync.Mutex
	path  string
	state snapshot
	wake  chan struct{}
}

func openSpool(dir string) (*spool, error) {
	if !filepath.IsAbs(dir) {
		return nil, errStateDirRequired
	}
	q := &spool{path: filepath.Join(dir, "deliveries.json"), wake: make(chan struct{}, 1)}
	b, err := os.ReadFile(q.path)
	if errors.Is(err, os.ErrNotExist) {
		err = q.commit(snapshot{})
	} else if err == nil {
		err = json.Unmarshal(b, &q.state)
	}
	if err != nil {
		return nil, err
	}
	return q, nil
}

func (q *spool) commit(s snapshot) error {
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	if len(b) > 8<<20 {
		return errSpoolFull
	}
	dir := filepath.Dir(q.path)
	f, err := os.CreateTemp(dir, ".webhook-*")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(f.Name()) }()
	if _, err = f.Write(b); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(f.Name(), q.path); err != nil {
		return err
	}
	q.state = s
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	return errors.Join(d.Sync(), d.Close())
}

func (q *spool) enqueue(payload []byte) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(payload) > 256<<10 || len(q.state.Pending) >= 1024 {
		return errRelayCapacity
	}
	if err := q.commit(snapshot{Last: q.state.Last + 1, Pending: append(q.state.Pending, payload)}); err != nil {
		return err
	}
	select {
	case q.wake <- struct{}{}:
	default:
	}
	return nil
}

func (q *spool) front() *addon.AddonRecordFrame {
	q.mu.Lock()
	defer q.mu.Unlock()
	n := len(q.state.Pending)
	if n == 0 {
		return nil
	}
	return &addon.AddonRecordFrame{Seq: q.state.Last - uint64(n) + 1, Payload: q.state.Pending[0]}
}

func (q *spool) ack(seq uint64) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.state.Pending) == 0 || seq != q.state.Last-uint64(len(q.state.Pending))+1 {
		return nil
	}
	return q.commit(snapshot{Last: q.state.Last, Pending: q.state.Pending[1:]})
}

func (a *receiver) RelayRecords(ctx context.Context, acks <-chan uint64) (<-chan *addon.AddonRecordFrame, error) {
	frames := make(chan *addon.AddonRecordFrame)
	go func() {
		defer close(frames)
		for {
			frame := a.queue.front()
			if frame == nil {
				select {
				case <-ctx.Done():
					return
				case <-a.queue.wake:
					continue
				}
			}
			select {
			case <-ctx.Done():
				return
			case frames <- frame:
			}
			select {
			case <-ctx.Done():
				return
			case ack, ok := <-acks:
				if !ok || ack != frame.Seq || a.queue.ack(ack) != nil {
					return
				}
				a.flushReport()
			}
		}
	}()
	return frames, nil
}
