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
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"

	"github.com/carverauto/serviceradar/go/pkg/durablefs"
)

// cameraPTZKey names one camera of one assignment. It is also what a marker
// file holds, so it carries no address or credential.
type cameraPTZKey struct {
	AssignmentID   string `json:"assignment_id"`
	VendorCameraID string `json:"vendor_camera_id"`
}

// cameraPTZMarkers records on disk which cameras may be moving, one file each,
// so an agent that died during a move stops them when it starts again.
type cameraPTZMarkers struct {
	dir string
}

func (m cameraPTZMarkers) path(key cameraPTZKey) string {
	sum := sha256.Sum256([]byte(key.AssignmentID + "\x00" + key.VendorCameraID))
	return filepath.Join(m.dir, hex.EncodeToString(sum[:])+".json")
}

func (m cameraPTZMarkers) add(key cameraPTZKey) error {
	// A camera that only changes direction is marked already.
	if _, err := os.Stat(m.path(key)); err == nil {
		return nil
	}
	data, err := json.Marshal(key)
	if err != nil {
		return err
	}
	if _, err := os.Stat(m.dir); err != nil {
		if err := durablefs.MkdirAll(m.dir, 0o700); err != nil {
			return err
		}
	}
	return durablefs.WriteFile(m.path(key), data, 0o600)
}

func (m cameraPTZMarkers) remove(key cameraPTZKey) error {
	if err := os.Remove(m.path(key)); !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// load returns the marked cameras. A file cut short by a crash names no camera
// and is skipped: no move was sent before its marker was complete.
func (m cameraPTZMarkers) load() ([]cameraPTZKey, error) {
	paths, err := filepath.Glob(filepath.Join(m.dir, "*.json"))
	if err != nil {
		return nil, err
	}
	keys := make([]cameraPTZKey, 0, len(paths))
	for _, path := range paths {
		data, readErr := os.ReadFile(path)
		if readErr != nil {
			err = errors.Join(err, readErr)
			continue
		}
		var key cameraPTZKey
		if json.Unmarshal(data, &key) == nil && key.AssignmentID != "" {
			keys = append(keys, key)
		}
	}
	return keys, err
}
