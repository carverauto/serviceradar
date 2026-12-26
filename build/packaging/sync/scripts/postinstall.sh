#!/bin/sh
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

# Create required directories
if [ -L /var/lib/serviceradar ]; then
    echo "Error: refusing symlinked /var/lib/serviceradar" >&2
    exit 1
fi
mkdir -p /var/lib/serviceradar
hold_shared_dir /etc/serviceradar

# Create checkers directory if this is the dusk component
if [ "${component_dir}" = "dusk" ]; then
    mkdir -p /etc/serviceradar/checkers
fi

# Set permissions
# Take every directory over before its entries are read, so that each name below
# still means the same file when its mode changes. Links are left alone.
failed="$(find /etc/serviceradar -type d \( -exec chown -h root:root {} \; -exec chmod 755 {} \; -o -print -quit \))"
if [ -n "$failed" ]; then
    echo "Error: could not take over $failed" >&2
    exit 1
fi
find /etc/serviceradar -type f -exec chmod 755 {} +
chown -h -R serviceradar:serviceradar /etc/serviceradar
# The directory itself goes to the service account as well, whoever had it before.
held_owner=serviceradar:serviceradar
held_mode=755
release_shared_dir

# Only try to manage service if it exists
if [ -f "/lib/systemd/system/serviceradar-${component_dir}.service" ]; then
    # Reload systemd
    systemctl daemon-reload

    # Enable and start service
    systemctl enable "serviceradar-${component_dir}"
    systemctl start "serviceradar-${component_dir}"
fi

# Set required capability for ICMP scanning if this is the agent
if [ "${component_dir}" = "agent" ] && [ -x /usr/local/bin/serviceradar-agent ]; then
    setcap cap_net_raw=+ep /usr/local/bin/serviceradar-agent
fi
