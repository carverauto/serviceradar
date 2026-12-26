#!/bin/bash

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

# Create serviceradar user if it doesn't exist
if ! id -u serviceradar &>/dev/null; then
    useradd -r -s /sbin/nologin -d /var/lib/serviceradar -c "ServiceRadar Service Account" serviceradar
fi

# Create necessary directories
if [ -L /etc/serviceradar ]; then
    echo "Error: refusing symlinked /etc/serviceradar" >&2
    exit 1
fi
mkdir -p /etc/serviceradar
mkdir -p /var/log/serviceradar

# Set ownership and permissions
chown -R serviceradar:serviceradar /var/log/serviceradar
chmod 755 /var/log/serviceradar

hold_shared_dir /var/lib/serviceradar
if [ -L /var/lib/serviceradar/faker ]; then
    echo "Error: refusing symlinked /var/lib/serviceradar/faker" >&2
    exit 1
fi
mkdir -p /var/lib/serviceradar/faker
chown -h -R serviceradar:serviceradar /var/lib/serviceradar/faker
chmod 755 /var/lib/serviceradar/faker
release_shared_dir

# The systemd service file should already be in place from the package
# Just reload systemd
systemctl daemon-reload

# Enable service but don't start it (let the user decide when to start)
if [ -f /lib/systemd/system/serviceradar-faker.service ]; then
    systemctl enable serviceradar-faker.service
fi

echo "ServiceRadar Faker service installed successfully."
echo "To start the service, run: systemctl start serviceradar-faker"
echo "To check status, run: systemctl status serviceradar-faker"
echo "Configuration file: /etc/serviceradar/faker.json"
echo "Data directory: /var/lib/serviceradar/faker"
echo "Log file: /var/log/serviceradar/faker.log"