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

package scalibrinventory

import (
	"os"
	"path/filepath"
	"slices"

	scalibrfilesystem "github.com/google/osv-scalibr/extractor/filesystem"
	"github.com/google/osv-scalibr/extractor/filesystem/os/apk"
	"github.com/google/osv-scalibr/extractor/filesystem/os/dpkg"
	"github.com/google/osv-scalibr/extractor/filesystem/os/rpm"
	scalibrfs "github.com/google/osv-scalibr/fs"
)

// packageDatabases lists, per OS package reader, every place under a scan root where
// its database can be. They are the only paths the osv-scalibr readers accept, so
// reading them finds what a walk of the whole root finds.
func packageDatabases() map[string][]string {
	return map[string][]string{
		dpkg.Name: {"var/lib/dpkg/status", "var/lib/dpkg/status.d", "usr/lib/opkg/status"},
		rpm.Name:  {"usr/lib/sysimage/rpm", "var/lib/rpm", "usr/share/rpm"},
		apk.Name:  {"lib/apk/db/installed", "usr/lib/apk/db/installed", "var/lib/apk/db/installed"},
	}
}

// packageDatabasePaths returns the package database paths to read under root. It
// returns nil, which means the whole root is walked, when an extractor is not one of
// the OS package readers.
//
// A path that resolves to one already listed is left out: distributions link an old
// location to the new one, and reading both would report every package twice. When
// root has no package database at all, every candidate is returned, so the readers
// still run and report that they found nothing.
func packageDatabasePaths(root *scalibrfs.ScanRoot, extractors []scalibrfilesystem.Extractor) []string {
	databases := packageDatabases()

	var (
		candidates []string
		found      []string
		seen       []os.FileInfo
	)

	for _, extractor := range extractors {
		paths, ok := databases[extractor.Name()]
		if !ok {
			return nil
		}

		for _, rel := range paths {
			path := filepath.Join(root.Path, filepath.FromSlash(rel))
			candidates = append(candidates, path)

			info, err := root.FS.Stat(rel)
			if err != nil || slices.ContainsFunc(seen, func(other os.FileInfo) bool { return os.SameFile(info, other) }) {
				continue
			}

			seen = append(seen, info)
			found = append(found, path)
		}
	}

	if len(found) == 0 {
		return candidates
	}

	return found
}
