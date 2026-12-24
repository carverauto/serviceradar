/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package agent

import (
	"context"
	"errors"
	"time"
)

const (
	// Messages are gathered this long, so that a busy assignment runs its plugin
	// a few times a second and not once per message.
	cameraEventsGather  = 100 * time.Millisecond
	cameraEventsTimeout = 20 * time.Second

	maxCameraEventsBatchMessages = 256
	maxCameraEventsBatchBytes    = 512 * 1024

	// Runs of a batch the plugin fails on, before looking for the message at fault.
	cameraEventsBatchAttempts = 3
)

// cameraEventItem is a message of a device or, with flushed set, a mark that is
// closed once everything before it was handled.
type cameraEventItem struct {
	device  *cameraEventDevice
	message string
	flushed chan struct{}
}

// dispatch hands queued messages to the plugin until the queue is closed. There
// is one dispatcher for an assignment, so a full queue holds back the devices
// and nothing is lost while the agent cannot store events.
func (l *cameraEventListener) dispatch(ctx context.Context) {
	for item := range l.queue {
		batch, marks := l.gather(item)
		l.handle(ctx, batch)
		for _, mark := range marks {
			close(mark)
		}
	}
}

// gather collects what arrives shortly after first. The states sent along with
// the batch count towards its size.
func (l *cameraEventListener) gather(first cameraEventItem) (batch []cameraEventItem, marks []chan struct{}) {
	size := 0
	devices := map[*cameraEventDevice]bool{}
	add := func(item cameraEventItem) (full bool) {
		if item.flushed != nil {
			marks = append(marks, item.flushed)
			return true
		}
		batch = append(batch, item)
		size += len(item.message)
		if !devices[item.device] {
			devices[item.device] = true
			size += len(item.device.state)
		}
		return len(batch) >= maxCameraEventsBatchMessages || size >= maxCameraEventsBatchBytes
	}
	if add(first) {
		return batch, marks
	}
	timer := time.NewTimer(cameraEventsGather)
	defer timer.Stop()
	for {
		select {
		case item, open := <-l.queue:
			if !open || add(item) {
				return batch, marks
			}
		case <-timer.C:
			return batch, marks
		}
	}
}

// handle offers a batch to the plugin until the plugin has dealt with it. When
// events cannot be stored it keeps trying. When the plugin itself fails on the
// batch, it halves it until the message at fault is alone, and drops that one.
func (l *cameraEventListener) handle(ctx context.Context, batch []cameraEventItem) {
	var backoff cameraEventBackoff
	for attempts := 0; len(batch) > 0 && ctx.Err() == nil; {
		remaining, err := l.offer(ctx, batch)
		if ctx.Err() != nil {
			return
		}
		if err == nil {
			attempts = 0
		} else if !errors.As(err, new(*pluginModuleLoadError)) {
			attempts++
			if attempts == cameraEventsBatchAttempts {
				l.manager.logger.Warn().Err(err).
					Str("assignment_id", l.assignment.AssignmentID).
					Int("messages", len(batch)).
					Bool("dropped", len(batch) == 1).
					Msg("Plugin failed on camera event messages")
				if half := len(batch) / 2; half > 0 {
					l.handle(ctx, batch[:half])
					l.handle(ctx, batch[half:])
				}
				return
			}
		}
		batch = remaining
		if len(batch) > 0 && !l.sleep(ctx, backoff.next("", 0)) {
			return
		}
	}
}

// offer runs the plugin once and returns the messages it has to see again.
func (l *cameraEventListener) offer(ctx context.Context, batch []cameraEventItem) ([]cameraEventItem, error) {
	request := cameraEventsRequest{Action: cameraEventsActionEvents}
	index := map[*cameraEventDevice]int{}
	for _, item := range batch {
		i, ok := index[item.device]
		if !ok {
			i = len(request.Devices)
			index[item.device] = i
			request.Devices = append(request.Devices, cameraEventsDeviceInput{ID: item.device.id, State: item.device.state})
		}
		request.Devices[i].Messages = append(request.Devices[i].Messages, item.message)
	}

	runCtx, cancel := context.WithTimeout(ctx, cameraEventsTimeout)
	defer cancel()
	document, err := l.deps.run(runCtx, l.assignment, request)
	if err != nil {
		return batch, err
	}
	answers := make(map[string]cameraEventsDeviceAnswer, len(document.Devices))
	for _, answer := range document.Devices {
		answers[answer.ID] = answer
	}
	for device := range index {
		if _, ok := answers[device.id]; !ok {
			return batch, errCameraEventsInvalidDocument
		}
	}

	var remaining []cameraEventItem
	for _, item := range batch {
		if answers[item.device.id].FailureClass == cameraEventsFailureEmit {
			remaining = append(remaining, item)
		}
	}
	for device := range index {
		answer := answers[device.id]
		if answer.FailureClass == cameraEventsFailureEmit {
			continue
		}
		device.state = answer.State
		if answer.FailureClass != "" {
			device.refuse(answer.FailureClass)
		}
	}
	return remaining, nil
}
