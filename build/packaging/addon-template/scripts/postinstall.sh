#!/bin/sh
# Post-install for an os-package native add-on. DORMANT BY DESIGN: it prepares the
# user/group, state dirs, and permissions, then daemon-reloads — but it deliberately
# does NOT `systemctl enable`/`start` anything. The ServiceRadar agent activates the
# add-on (enables the unit / launches the go-plugin) only when it is enabled for this
# host in Edge Ops. Enabling here would bypass per-agent targeting and approval.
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
lock_state_dir /var/lib/serviceradar/example-addon
lock_state_dir /var/lib/serviceradar/example-addon/spool
set_state_dir /var/lib/serviceradar/example-addon/spool 0750
set_state_dir /var/lib/serviceradar/example-addon 0750
release_shared_dir

hold_shared_dir /etc/serviceradar 0755
if [ -L /etc/serviceradar/serviceradar-addon-example.json ]; then
    echo "Error: refusing symlinked /etc/serviceradar/serviceradar-addon-example.json" >&2
    exit 1
fi
if [ -f /etc/serviceradar/serviceradar-addon-example.json ]; then
    chown -h root:serviceradar /etc/serviceradar/serviceradar-addon-example.json
    chmod 0640 /etc/serviceradar/serviceradar-addon-example.json
fi
release_shared_dir

if [ -x /usr/local/lib/serviceradar/bin/serviceradar-addon-example ]; then
    chown root:root /usr/local/lib/serviceradar/bin/serviceradar-addon-example
    chmod 0755 /usr/local/lib/serviceradar/bin/serviceradar-addon-example
fi

if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload || true
fi

cat <<'EOF'
ServiceRadar Example native add-on installed (inactive).
It activates automatically once enabled for this agent in Edge Ops. To run it
standalone for testing only (bypasses Edge Ops governance):
  systemctl enable --now serviceradar-addon-example.timer
EOF
