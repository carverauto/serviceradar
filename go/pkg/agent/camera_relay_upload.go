package agent

import (
	"context"
	"errors"
	"fmt"
	"io"
	"time"

	"github.com/carverauto/serviceradar/proto"
)

// cameraRelayMedia is a source being read in the background. chunks holds one
// upload's worth, so a source ahead of its uploads waits.
type cameraRelayMedia struct {
	chunks chan *proto.MediaChunk
	// err is why the source ended, nil after a final chunk. It is set before
	// chunks closes and read only after.
	err  error
	stop context.CancelFunc
}

func (m *cameraRelayManager) receiveMedia(
	ctx context.Context,
	spec cameraRelaySessionSpec,
	stream cameraRelayChunkStream,
) *cameraRelayMedia {
	ctx, stop := context.WithCancel(ctx)
	media := &cameraRelayMedia{chunks: make(chan *proto.MediaChunk, cameraRelayMaxUploadChunks), stop: stop}

	go func() {
		defer close(media.chunks)
		for {
			if err := ctx.Err(); err != nil {
				media.err = err
				return
			}
			chunk, err := stream.Recv(ctx)
			if err != nil {
				media.err = err
				return
			}
			if err := ctx.Err(); err != nil {
				media.err = err
				return
			}
			mediaChunk := buildMediaChunk(spec, chunk)
			m.publishAccessUnitDigest(spec, mediaChunk, chunk.PTSClockRate)

			select {
			case media.chunks <- mediaChunk:
			case <-ctx.Done():
				media.err = ctx.Err()
				return
			}
			if chunk.IsFinal {
				return
			}
		}
	}()

	return media
}

// next waits for one chunk and takes the others already waiting, up to one
// upload's worth. It reports false once the source has ended.
func (c *cameraRelayMedia) next() ([]*proto.MediaChunk, bool) {
	batch := make([]*proto.MediaChunk, 0, cameraRelayMaxUploadChunks)
	chunk, open := <-c.chunks
	for open {
		batch = append(batch, chunk)
		if len(batch) == cameraRelayMaxUploadChunks {
			return batch, true
		}
		select {
		case chunk, open = <-c.chunks:
		default:
			return batch, true
		}
	}
	return batch, false
}

// close stops the reader and returns once it is gone, so that the caller may
// close the source.
func (c *cameraRelayMedia) close() {
	c.stop()
	for open := true; open; {
		_, open = <-c.chunks
	}
}

// relayMedia uploads the source's media until either side ends, and returns why.
//
// Every chunk leaves as soon as the upload before it has returned. Chunks share
// an upload only when they arrived during that one, so a slow link still sends
// several at a time, but no frame waits for later frames: viewers would get them
// in bursts and freeze in between.
func (m *cameraRelayManager) relayMedia(
	ctx context.Context,
	spec cameraRelaySessionSpec,
	stream cameraRelayChunkStream,
) (string, cameraRelayFailure) {
	media := m.receiveMedia(ctx, spec, stream)
	defer media.close()

	uploader := cameraRelayUploader{gateway: m.gateway, spec: spec}
	for open := true; open && ctx.Err() == nil; {
		var batch []*proto.MediaChunk
		batch, open = media.next()
		if len(batch) == 0 || ctx.Err() != nil {
			continue
		}

		switch err := uploader.upload(ctx, batch); {
		case errors.Is(err, errCameraRelayDrainRequested):
			m.logger.Info().
				Str("relay_session_id", spec.RelaySessionID).
				Str("media_ingest_id", spec.MediaIngestID).
				Msg("Camera relay drain acknowledged by upstream")
			return "camera relay drain acknowledged", cameraRelayFailure{}
		case err != nil:
			m.logger.Warn().Err(err).Str("relay_session_id", spec.RelaySessionID).Msg("Camera relay upload failed")
			return cameraRelayReasonUploadFailed, cameraRelayFailure{}
		case batch[len(batch)-1].GetIsFinal():
			return cameraRelayReasonSourceCompleted, cameraRelayFailure{}
		}
	}

	// A source that failed says more than the cancellation that raced with it.
	media.close()
	err := media.err
	if err == nil {
		err = ctx.Err()
	}
	switch {
	case errors.Is(err, io.EOF):
		return "camera relay source EOF", cameraRelayFailure{}
	case errors.Is(err, context.Canceled), errors.Is(err, context.DeadlineExceeded):
		return "camera relay cancelled", relaySourceFailure(ctx, err)
	default:
		return cameraRelayReasonSourceFailed, relaySourceFailure(ctx, err)
	}
}

type cameraRelayUploader struct {
	gateway      cameraRelayGateway
	spec         cameraRelaySessionSpec
	lastSequence uint64
	sentBytes    uint64
	heartbeatAt  time.Time
}

func (u *cameraRelayUploader) upload(ctx context.Context, batch []*proto.MediaChunk) error {
	resp, err := u.gateway.UploadMedia(ctx, batch)
	if err != nil {
		return fmt.Errorf("upload media: %w", err)
	}
	if relayDrainRequested(resp.GetMessage()) {
		return errCameraRelayDrainRequested
	}

	u.lastSequence = max(u.lastSequence, resp.GetLastSequence())
	for _, chunk := range batch {
		u.sentBytes += uint64(len(chunk.GetPayload()))
		u.lastSequence = max(u.lastSequence, chunk.GetSequence())
	}

	if time.Since(u.heartbeatAt) < cameraRelayHeartbeatInterval {
		return nil
	}
	u.heartbeatAt = time.Now()
	return u.heartbeat(ctx)
}

func (u *cameraRelayUploader) heartbeat(ctx context.Context) error {
	resp, err := u.gateway.HeartbeatRelaySession(ctx, &proto.RelayHeartbeat{
		RelaySessionId: u.spec.RelaySessionID,
		MediaIngestId:  u.spec.MediaIngestID,
		AgentId:        u.spec.AgentID,
		LastSequence:   u.lastSequence,
		SentBytes:      u.sentBytes,
		TimestampUnix:  time.Now().Unix(),
	})
	if err != nil {
		return fmt.Errorf("heartbeat relay session: %w", err)
	}
	if relayDrainRequested(resp.GetMessage()) {
		return errCameraRelayDrainRequested
	}
	return nil
}
