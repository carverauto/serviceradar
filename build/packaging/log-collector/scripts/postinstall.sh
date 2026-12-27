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

# Post-install script for ServiceRadar Log Collector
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
chmod 755 /usr/local/bin/serviceradar-log-collector
chown serviceradar:serviceradar /usr/local/bin/serviceradar-log-collector

hold_shared_dir /etc/serviceradar
if [ -L /etc/serviceradar/log-collector.toml ]; then
    echo "Error: refusing symlinked /etc/serviceradar/log-collector.toml" >&2
    exit 1
fi
chown -h serviceradar:serviceradar /etc/serviceradar/log-collector.toml
chmod 644 /etc/serviceradar/log-collector.toml
release_shared_dir

# Set required capability for binding to privileged ports (514/udp)
if [ -x /usr/local/bin/serviceradar-log-collector ]; then
    setcap cap_net_bind_service=+ep /usr/local/bin/serviceradar-log-collector || {
        echo "Warning: Failed to set cap_net_bind_service capability on /usr/local/bin/serviceradar-log-collector"
        echo "  sudo setcap cap_net_bind_service=+ep /usr/local/bin/serviceradar-log-collector"
    }
fi

# Enable and start the service
systemctl daemon-reload
systemctl enable serviceradar-log-collector
if ! systemctl start serviceradar-log-collector; then
    echo "WARNING: Failed to start serviceradar-log-collector service. Please check the logs."
    echo "Run: journalctl -u serviceradar-log-collector.service"
fi

# Configure SELinux if it's enabled
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" != "Disabled" ]; then
    echo "Configuring SELinux policies..."
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -v /usr/local/bin/serviceradar-log-collector
    fi
fi

echo "ServiceRadar Log Collector installed successfully!"
