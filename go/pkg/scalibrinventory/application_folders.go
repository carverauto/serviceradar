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
	"context"
	"errors"
	"io/fs"
	"path/filepath"
	"slices"
	"strings"

	"github.com/shirou/gopsutil/v3/disk"
)

// applicationSkipDirectories returns the folders below root that hold no
// software of this host. A snap is an image with the libraries of another
// distribution release, and the revisions it replaced stay mounted.
func applicationSkipDirectories(root string, operator []string, mounts []disk.PartitionStat) []string {
	skip := slices.Clone(operator)
	for _, folder := range append(builtinSkipDirectories(), "/snap", "/var/lib/snapd", "/.snapshots", "/home/.snapshots") {
		skip = append(skip, filepath.Join(root, folder))
	}
	for _, mount := range mounts {
		// A scan root that is itself such a mount was asked for.
		if isForeignMount(mount) && mount.Mountpoint != filepath.Clean(root) {
			skip = append(skip, mount.Mountpoint)
		}
	}

	return resolveSkipDirectories([]string{root}, skip).Dirs
}

// hostMounts returns the file systems that the host has mounted.
func hostMounts(ctx context.Context) ([]disk.PartitionStat, error) {
	mounts, err := disk.PartitionsWithContext(ctx, true)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}

	return mounts, err
}

// foreignFileSystems lists the kinds of file systems that do not hold the
// installation of this host.
func foreignFileSystems() map[string][]string {
	return map[string][]string{
		"files of other hosts": {
			"9p", "afs", "autofs", "beegfs", "ceph", "cifs", "davfs", "glusterfs", "gpfs", "lustre",
			"nfs", "nfs4", "smb3", "smbfs",
		},
		"views of the kernel": {
			"bpf", "cgroup", "cgroup2", "configfs", "debugfs", "devpts", "devtmpfs", "proc", "securityfs", "sysfs", "tracefs",
		},
		"images and containers": {"iso9660", "overlay", "squashfs"},
	}
}

func isForeignMount(mount disk.PartitionStat) bool {
	switch mount.Mountpoint {
	case "/":
		// In a container this is an overlay.
		return false
	case "/etc", "/opt", "/usr":
		// An extension image adds its files to these with an overlay.
		if mount.Fstype == "overlay" {
			return false
		}
	}
	if strings.HasPrefix(mount.Fstype, "fuse.") {
		return true
	}
	for _, kinds := range foreignFileSystems() {
		if slices.Contains(kinds, mount.Fstype) {
			return true
		}
	}

	return false
}
