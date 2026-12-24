package agent

import (
	"context"
	"errors"
	"io"
	"time"

	"github.com/carverauto/serviceradar/proto"
)

const (
	controlStreamReconnectDelay    = 5 * time.Second
	maxControlStreamReconnectDelay = 60 * time.Second
	// A stream that lasted this long was accepted, so its end is not a refusal.
	controlStreamAcceptedAfter = time.Minute
)

// controlStreamBackoff spaces attempts to open the control stream. Attempts that
// keep ending early, as when the gateway refuses this agent, wait longer each time.
type controlStreamBackoff struct {
	next time.Duration
}

// after returns how long to wait once a stream that lived this long has ended.
func (b *controlStreamBackoff) after(lived time.Duration) time.Duration {
	if b.next == 0 || lived >= controlStreamAcceptedAfter {
		b.next = controlStreamReconnectDelay
	}

	delay := b.next
	b.next = min(b.next*2, maxControlStreamReconnectDelay)

	return delay
}

func (p *PushLoop) controlStreamLoop(ctx context.Context) {
	var backoff controlStreamBackoff

	for {
		select {
		case <-ctx.Done():
			return
		case <-p.stopCh:
			return
		default:
		}

		if !p.isEnrolled() {
			time.Sleep(time.Second)
			continue
		}

		if !p.gateway.IsConnected() {
			p.logger.Warn().Msg("Control stream unavailable; reconnecting to gateway")

			if err := p.gateway.ReconnectWithBackoff(ctx); err != nil {
				p.logger.Warn().Err(err).Msg("Control stream gateway reconnect failed")
				continue
			}
		}

		opened := time.Now()
		p.runControlStream(ctx)

		select {
		case <-ctx.Done():
			return
		case <-p.stopCh:
			return
		case <-time.After(backoff.after(time.Since(opened))):
		}
	}
}

// runControlStream opens one control stream and serves it until it ends. The
// gateway connection outlives the stream unless the connection itself is unusable,
// because camera relays and every other gateway call share it.
func (p *PushLoop) runControlStream(ctx context.Context) {
	stream, err := p.gateway.ControlStream(ctx)
	if err != nil {
		p.logger.Warn().Err(err).Msg("Control stream connection failed")
		return
	}

	sender := newControlStreamSender(stream)
	p.setControlStreamSender(sender)

	defer func() {
		sender.Close()
		p.setControlStreamSender(nil)
	}()

	if err = p.openControlStream(sender); err != nil {
		p.logger.Warn().Err(err).Msg("Failed to send control stream hello")
		err = helloRefusal(stream, err)
	} else {
		err = p.handleControlStream(ctx, stream, sender)
	}

	if !errors.Is(err, io.EOF) {
		p.logger.Warn().Err(err).Msg("Control stream ended with error")
	}

	if !p.gateway.ControlStreamEnded(err) && ctx.Err() == nil {
		p.logger.Info().Msg("Control stream ended; keeping the gateway connection and opening a new stream")
	}
}

type controlStreamReceiver interface {
	Recv() (*proto.ControlStreamResponse, error)
}

// helloRefusal is the error that ended a stream whose hello could not be sent. A
// send that found the stream ended returns io.EOF, and the stream's status, as a
// refused client certificate, is read from it.
func helloRefusal(stream controlStreamReceiver, err error) error {
	if errors.Is(err, io.EOF) {
		_, err = stream.Recv()
	}

	return err
}
