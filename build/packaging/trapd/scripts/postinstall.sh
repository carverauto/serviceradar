#!/bin/bash

# Copyright 2023 Carver Automation Corporation.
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

# Post-install script for ServiceRadar trapd Server
set -e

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
    held_owner="$(stat -c '%u:%g' "$1")"
    held_mode="$(stat -c '%a' "$1")"
    held_dir="$1"
    chown -h root:root "$held_dir"
    chmod go-w "$held_dir"
}

release_shared_dir() {
    [ -n "$held_dir" ] || return 0
    chown -h "$held_owner" "$held_dir"
    chmod "$held_mode" "$held_dir"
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
chown serviceradar:serviceradar /var/log/serviceradar

# Set proper ownership and permissions
chmod 755 /usr/local/bin/serviceradar-trapd
chown serviceradar:serviceradar /usr/local/bin/serviceradar-trapd

hold_shared_dir /etc/serviceradar
if [ -L /etc/serviceradar/trapd.json ]; then
    echo "Error: refusing symlinked /etc/serviceradar/trapd.json" >&2
    exit 1
fi
chown -h serviceradar:serviceradar /etc/serviceradar/trapd.json
chmod 644 /etc/serviceradar/trapd.json
release_shared_dir

# Set required capability for to listen for SNMP traps
if [ -x /usr/local/bin/serviceradar-trapd ]; then
    setcap cap_net_raw=+ep /usr/local/bin/serviceradar-trapd || {
        echo "Warning: Failed to set cap_net_raw capability on /usr/local/bin/serviceradar-trapd"
        echo "  sudo setcap cap_net_raw=+ep /usr/local/bin/serviceradar-trapd"
    }
fi

# Enable and start the service
systemctl daemon-reload
systemctl enable serviceradar-trapd
if ! systemctl start serviceradar-trapd; then
    echo "WARNING: Failed to start serviceradar-trapd service. Please check the logs."
    echo "Run: journalctl -u serviceradar-trapd.service"
fi

# Configure SELinux if it's enabled
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" != "Disabled" ]; then
    echo "Configuring SELinux policies..."
    # Set correct context for binary
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -v /usr/local/bin/serviceradar-trapd
    fi
fi

echo "ServiceRadar trapd Server installed successfully!"