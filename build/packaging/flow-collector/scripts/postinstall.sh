#!/bin/bash

# Copyright 2025 Carver Automation Corporation.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Post-install script for ServiceRadar Flow Collector
set -e

# What /var/lib and /etc resolve to is trusted: only root can change it, and root may
# have made one of them, or /var, a link. It is resolved once, here. The rest of a
# path is not trusted, because the service account may be able to replace entries
# there, so in_dir compares it literally.
real_state_dir="$(cd -P /var/lib && /bin/pwd -P)/serviceradar"
real_config_dir="$(cd -P /etc && /bin/pwd -P)/serviceradar"

# in_dir DIR COMMAND...
# Run COMMAND on ".", from inside DIR, if the shell really is in DIR and not in the
# target of a link. Whatever happens to the path afterwards, the command reaches that
# directory. /bin/pwd asks the kernel where the shell is. The builtin is not used,
# because in bash it answers from the path name that cd was given.
in_dir() (
    dir="$1"
    shift
    case "$dir" in
        /var/lib/serviceradar*) expected="$real_state_dir${dir#/var/lib/serviceradar}" ;;
        /etc/serviceradar*) expected="$real_config_dir${dir#/etc/serviceradar}" ;;
        *)
            echo "Error: $dir is not in a shared directory" >&2
            exit 1
            ;;
    esac
    cd -P "$dir" || exit 1
    if [ "$(/bin/pwd -P)" != "$expected" ]; then
        echo "Error: refusing symlinked $dir" >&2
        exit 1
    fi
    "$@" .
)

# Print the write access that group and others have to a directory, as a chmod
# argument. A lock takes away nothing else, so nothing else is saved and given back:
# the setuid, setgid and sticky bits never pass through this script.
shared_write_access() {
    access="$(in_dir "$1" stat -c '%A')" || return 1
    case "$access" in
        ?????w??w*) echo go+w ;;
        ?????w*) echo g+w ;;
        ????????w*) echo o+w ;;
        *) echo go-w ;;
    esac
}

# The service account may own a shared directory and can then replace its entries.
# Hold the directory as root while paths below it change, then give it back with
# the owner and mode it had, also when this script stops early.
held_dir=""
hold_shared_dir() {
    if [ -L "$1" ]; then
        echo "Error: refusing symlinked $1" >&2
        exit 1
    fi
    mkdir -p "$1"
    held_owner="$(in_dir "$1" stat -c '%u:%g')"
    held_mode="$(shared_write_access "$1")"
    held_dir="$1"
    in_dir "$1" chown root:root
    in_dir "$1" chmod go-w
}

release_shared_dir() {
    [ -n "$held_dir" ] || return 0
    in_dir "$held_dir" chown "$held_owner"
    in_dir "$held_dir" chmod "$held_mode"
    held_dir=""
}
trap release_shared_dir EXIT
trap 'exit 1' HUP INT TERM

# Create serviceradar group if it doesn't exist
if ! getent group serviceradar >/dev/null; then
    groupadd --system serviceradar
fi

# Create serviceradar user if it doesn't exist
if ! id -u serviceradar >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin -g serviceradar serviceradar
fi

mkdir -p /var/log/serviceradar
if [ -L /var/lib/serviceradar ]; then
    echo "Error: refusing symlinked /var/lib/serviceradar" >&2
    exit 1
fi
mkdir -p /var/lib/serviceradar
chown serviceradar:serviceradar /var/log/serviceradar
in_dir /var/lib/serviceradar chown serviceradar:serviceradar

# Set proper ownership and permissions
chmod 755 /usr/local/bin/serviceradar-flow-collector
chown serviceradar:serviceradar /usr/local/bin/serviceradar-flow-collector

hold_shared_dir /etc/serviceradar
if [ -L /etc/serviceradar/flow-collector.json ]; then
    echo "Error: refusing symlinked /etc/serviceradar/flow-collector.json" >&2
    exit 1
fi
chown -h serviceradar:serviceradar /etc/serviceradar/flow-collector.json
chmod 644 /etc/serviceradar/flow-collector.json
release_shared_dir

# Set required capability for binding to privileged ports if configured
if [ -x /usr/local/bin/serviceradar-flow-collector ]; then
    setcap cap_net_bind_service=+ep /usr/local/bin/serviceradar-flow-collector || {
        echo "Warning: Failed to set cap_net_bind_service on /usr/local/bin/serviceradar-flow-collector"
        echo "  sudo setcap cap_net_bind_service=+ep /usr/local/bin/serviceradar-flow-collector"
    }
fi

# Enable and start the service
systemctl daemon-reload
systemctl enable serviceradar-flow-collector
if ! systemctl start serviceradar-flow-collector; then
    echo "WARNING: Failed to start serviceradar-flow-collector service. Please check the logs."
    echo "Run: journalctl -u serviceradar-flow-collector.service"
fi

# Configure SELinux if it's enabled
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" != "Disabled" ]; then
    echo "Configuring SELinux policies..."
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -v /usr/local/bin/serviceradar-flow-collector
    fi
fi

echo "ServiceRadar Flow Collector installed successfully!"
