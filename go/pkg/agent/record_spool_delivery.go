/*
 * Copyright 2026 Carver Automation Corporation.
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

import "github.com/carverauto/serviceradar/go/pkg/edge/spool"

// deliveryRequests holds one pending request per delivery lane. A request made
// while another is pending joins it: one delivery run sends everything stored.
type deliveryRequests map[spool.LaneKey]chan struct{}

func newDeliveryRequests(lanes []spool.LaneKey) deliveryRequests {
	requests := make(deliveryRequests, len(lanes))
	for _, lane := range lanes {
		requests[lane] = make(chan struct{}, 1)
	}
	return requests
}

// RequestDelivery asks the lane's sender to deliver now instead of at its next
// poll. Call it after the append, so the run it causes sees the record. It never
// blocks; a lane outside the configured taxonomy has no sender and is ignored.
func (s *RecordSpool) RequestDelivery(lane spool.LaneKey) {
	select {
	case s.delivery[lane] <- struct{}{}:
	default:
	}
}

// DeliveryRequested yields once for the requests made since it last yielded.
func (s *RecordSpool) DeliveryRequested(lane spool.LaneKey) <-chan struct{} { return s.delivery[lane] }
