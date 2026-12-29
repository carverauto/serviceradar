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

import (
	"errors"
	"math"
	"testing"
	"time"
)

func TestNextManagedCertificatePolicyBackoff(t *testing.T) {
	errBoom := errors.New("policy signature invalid")

	cases := []struct {
		name    string
		current time.Duration
		err     error
		want    time.Duration
	}{
		{name: "initial failure doubles to 20s", current: 10 * time.Second, err: errBoom, want: 20 * time.Second},
		{name: "20s doubles to 40s", current: 20 * time.Second, err: errBoom, want: 40 * time.Second},
		{name: "40s doubles to 80s", current: 40 * time.Second, err: errBoom, want: 80 * time.Second},
		{name: "80s doubles to 160s", current: 80 * time.Second, err: errBoom, want: 160 * time.Second},
		{name: "160s caps at 5m", current: 160 * time.Second, err: errBoom, want: 5 * time.Minute},
		{name: "capped failure stays at 5m", current: 5 * time.Minute, err: errBoom, want: 5 * time.Minute},
		{name: "zero current floors at base before doubling", current: 0, err: errBoom, want: 20 * time.Second},
		{name: "overflow caps at 5m", current: time.Duration(math.MaxInt64/2 + 1), err: errBoom, want: 5 * time.Minute},
		{name: "success resets capped backoff to 10s", current: 5 * time.Minute, err: nil, want: 10 * time.Second},
		{name: "success keeps base at 10s", current: 10 * time.Second, err: nil, want: 10 * time.Second},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := nextManagedCertificatePolicyBackoff(tc.current, tc.err); got != tc.want {
				t.Fatalf("nextManagedCertificatePolicyBackoff(%v, %v) = %v, want %v", tc.current, tc.err, got, tc.want)
			}
		})
	}
}
