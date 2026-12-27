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
    if [ ! -d "$1" ]; then
        mkdir -p "$1"
        if [ -n "${2:-}" ]; then
            chmod "$2" "$1"
            chmod ug-s "$1"
        fi
    fi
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

# Create a state directory, or take over an existing one, as root. Lock parents
# before children, and set the final owner and mode children first.
lock_state_dir() {
    if [ -L "$1" ]; then
        echo "Error: refusing symlinked $1" >&2
        exit 1
    fi
    mkdir -p "$1"
    chown -h root:root "$1"
    chmod go-w "$1"
}

set_state_dir() {
    chown -h root:serviceradar "$1"
    chmod "$2" "$1"
    chmod ug-s "$1"
}

if ! getent group serviceradar >/dev/null; then
    groupadd --system serviceradar
fi

if ! id -u serviceradar >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin -g serviceradar serviceradar
fi

hold_shared_dir /var/lib/serviceradar
lock_state_dir /var/lib/serviceradar/bumblebee
lock_state_dir /var/lib/serviceradar/bumblebee/cache
lock_state_dir /var/lib/serviceradar/bumblebee/catalog
lock_state_dir /var/lib/serviceradar/bumblebee/profile
lock_state_dir /var/lib/serviceradar/bumblebee/spool
lock_state_dir /var/lib/serviceradar/bumblebee/spool/runs
lock_state_dir /var/lib/serviceradar/bumblebee/tmp
set_state_dir /var/lib/serviceradar/bumblebee/tmp 0770
set_state_dir /var/lib/serviceradar/bumblebee/spool/runs 0750
set_state_dir /var/lib/serviceradar/bumblebee/spool 0750
set_state_dir /var/lib/serviceradar/bumblebee/profile 0770
set_state_dir /var/lib/serviceradar/bumblebee/catalog 0770
set_state_dir /var/lib/serviceradar/bumblebee/cache 0770
set_state_dir /var/lib/serviceradar/bumblebee 0770
release_shared_dir

hold_shared_dir /etc/serviceradar 0755
if [ -L /etc/serviceradar/bumblebee-scan.json ]; then
    echo "Error: refusing symlinked /etc/serviceradar/bumblebee-scan.json" >&2
    exit 1
fi
if [ -f /etc/serviceradar/bumblebee-scan.json ]; then
    chown -h root:serviceradar /etc/serviceradar/bumblebee-scan.json
    chmod 0640 /etc/serviceradar/bumblebee-scan.json
fi
release_shared_dir

if [ -x /usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan ]; then
    chown root:root /usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan
    chmod 0755 /usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan
fi

if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload || true
fi

cat <<'EOF'
ServiceRadar Bumblebee scanner add-on installed.
Enable it after configuring /etc/serviceradar/bumblebee-scan.json with:
  systemctl enable --now serviceradar-bumblebee-scan.timer
EOF
