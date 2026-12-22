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
	"errors"
	"io"
	"io/fs"

	scalibrfs "github.com/google/osv-scalibr/fs"
)

// hostFS is the file system of a host whose files can change while they are
// read.
type hostFS struct {
	scalibrfs.FS
	// unreadable is called for a folder that could not be read. osv-scalibr
	// only logs that. It can be nil.
	unreadable func()
}

func (h hostFS) Open(name string) (fs.File, error) {
	info, statErr := h.Stat(name)
	isFolder := statErr == nil && info.IsDir()

	file, err := h.FS.Open(name)
	if err != nil && isFolder {
		h.report(err)
	}
	if folder, ok := file.(fs.ReadDirFile); ok && err == nil && isFolder {
		file = hostFolder{ReadDirFile: folder, report: h.report}
	}

	return file, err
}

func (h hostFS) report(err error) {
	if h.unreadable != nil && !errors.Is(err, fs.ErrNotExist) {
		h.unreadable()
	}
}

type hostFolder struct {
	fs.ReadDirFile
	report func(error)
}

// ReadDir never returns nothing without an error. That happens when files
// disappear while the folder is read, and osv-scalibr crashes on it.
func (f hostFolder) ReadDir(count int) ([]fs.DirEntry, error) {
	entries, err := f.ReadDirFile.ReadDir(count)
	for count > 0 && len(entries) == 0 && err == nil {
		entries, err = f.ReadDirFile.ReadDir(count)
	}
	if err != nil && !errors.Is(err, io.EOF) {
		f.report(err)
	}

	return entries, err
}
