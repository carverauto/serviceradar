#!/bin/sh
set -e

# Without a mode argument, the directory is closed to group and others while it is
# locked, and the mode it had is left in locked_mode for the caller to give back.
lock_runtime_dir() {
    dir="$1"
    mode="${2:-}"
    if [ -L "$dir" ]; then
        echo "Error: refusing symlinked $dir" >&2
        exit 1
    fi
    if [ -e "$dir" ] && [ ! -d "$dir" ]; then
        echo "Error: expected directory at $dir" >&2
        exit 1
    fi
    mkdir -p "$dir"
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        echo "Error: refusing non-directory $dir" >&2
        exit 1
    fi
    if [ -z "$mode" ]; then
        locked_mode="$(stat -c '%a' "$dir")"
    fi
    chown -h root:root "$dir"
    if [ -n "$mode" ]; then
        chmod "$mode" "$dir"
    else
        chmod go-w "$dir"
    fi
}

own_runtime_dir() {
    dir="$1"
    mode="$2"
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        echo "Error: refusing non-directory $dir" >&2
        exit 1
    fi
    chown -h serviceradar:serviceradar "$dir"
    chmod "$mode" "$dir"
}

# Create serviceradar group if it doesn't exist
if ! getent group serviceradar >/dev/null; then
    groupadd --system serviceradar
fi

# Create serviceradar user if it doesn't exist
if ! id -u serviceradar >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin -g serviceradar serviceradar
fi

# Create required directories. /etc/serviceradar stays root-owned so the
# service account cannot replace the host-trust enrollment record.
lock_runtime_dir /etc/serviceradar 0755
mkdir -p /usr/lib/serviceradar/addons
chmod 755 /usr/lib/serviceradar/addons
chown -h root:root /usr/lib/serviceradar/addons

# Repair or create the agent runtime directory skeleton without recursive chown.
# Lock parents to root:root 0755 top-down before creating/checking children so a
# running service process cannot swap an intermediate path with a symlink, then
# restore service ownership bottom-up while each parent remains root-locked.
lock_runtime_dir /var/lib/serviceradar 0755
lock_runtime_dir /var/lib/serviceradar/agent 0755
lock_runtime_dir /var/lib/serviceradar/agent/tmp 0755
lock_runtime_dir /var/lib/serviceradar/agent/versions 0755
lock_runtime_dir /var/lib/serviceradar/agent/versions/seed-installed 0755
rm -f /var/lib/serviceradar/agent/versions/seed-installed/serviceradar-agent.new
own_runtime_dir /var/lib/serviceradar/agent/versions/seed-installed 0755
own_runtime_dir /var/lib/serviceradar/agent/versions 0755
own_runtime_dir /var/lib/serviceradar/agent/tmp 0755
own_runtime_dir /var/lib/serviceradar/agent 0755

# The cache and endpoint-inventory trees belong to the service account, contents
# included. Endpoint-inventory state dirs: the agent writes its runtime profile
# here as the serviceradar user. Create and own this subtree explicitly so a stale
# root-owned directory cannot permanently defer the config-version ack (fj #4301).
# Its subdirectories keep their mode, which the scanner add-on's unit manages.
# Do not recursively chown the shared state root. Native add-ons keep root-owned
# state below it and may intentionally drop CAP_DAC_OVERRIDE; taking ownership of
# those directories while the add-on remains running makes its next write fail.
lock_runtime_dir /var/lib/serviceradar/cache 0755
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory 0750
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory/profile
inventory_profile_mode="$locked_mode"
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory/spool
inventory_spool_mode="$locked_mode"
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory/cache
inventory_cache_mode="$locked_mode"
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory/tmp
inventory_tmp_mode="$locked_mode"
chmod "$inventory_profile_mode" /var/lib/serviceradar/endpoint-inventory/profile
chmod "$inventory_spool_mode" /var/lib/serviceradar/endpoint-inventory/spool
chmod "$inventory_cache_mode" /var/lib/serviceradar/endpoint-inventory/cache
chmod "$inventory_tmp_mode" /var/lib/serviceradar/endpoint-inventory/tmp
chown -h -R serviceradar:serviceradar /var/lib/serviceradar/cache
chown -h -R serviceradar:serviceradar /var/lib/serviceradar/endpoint-inventory
own_runtime_dir /var/lib/serviceradar/endpoint-inventory 0750
own_runtime_dir /var/lib/serviceradar/cache 0755

# Release the shared state root last. Nothing below it may be changed by path as
# root after this line, because the service account can replace its entries.
own_runtime_dir /var/lib/serviceradar 0755

lock_runtime_dir /etc/serviceradar/sidecars 0750

# Create checkers/sweep directory if it doesnt already exist
lock_runtime_dir /etc/serviceradar/checkers
checkers_mode="$locked_mode"
lock_runtime_dir /etc/serviceradar/checkers/sweep
chmod "$locked_mode" /etc/serviceradar/checkers/sweep

# Set permissions. agent.json and the certificate directory stay service-owned
# so the agent can renew its runtime certificate. host-trust is the root-owned
# identity and CA the privileged helper reads, and this upgrade must not chown it.
if [ -L /etc/serviceradar/agent.json ]; then
    echo "Error: refusing symlinked /etc/serviceradar/agent.json" >&2
    exit 1
fi
if [ -f /etc/serviceradar/agent.json ]; then
    chown -h serviceradar:serviceradar /etc/serviceradar/agent.json
fi
if [ -L /etc/serviceradar/host-trust ]; then
    echo "Error: refusing symlinked /etc/serviceradar/host-trust" >&2
    exit 1
fi
if [ -d /etc/serviceradar/host-trust ]; then
    chown -h root:root /etc/serviceradar/host-trust
    chmod 0755 /etc/serviceradar/host-trust
fi
chown -h -R serviceradar:serviceradar /etc/serviceradar/checkers
chmod "$checkers_mode" /etc/serviceradar/checkers
chown -h -R serviceradar:serviceradar /etc/serviceradar/sidecars
chmod 755 /etc/serviceradar/

if [ -x /usr/local/bin/serviceradar-agent-updater ]; then
    chown root:serviceradar /usr/local/bin/serviceradar-agent-updater
    chmod 4750 /usr/local/bin/serviceradar-agent-updater
fi

# Privileged add-on binaries live under /usr/lib/serviceradar/addons. Without a
# persistent bin_t fcontext, a later restorecon resets them to usr_t/lib_t and
# systemd exec fails with status=203/EXEC. Register the legacy staging context
# for compatibility, but never mutate that service-writable tree as root.
# Idempotent: skip add if the fcontext already exists.
if command -v semanage >/dev/null 2>&1; then
    if ! semanage fcontext -l 2>/dev/null | grep -F '/usr/lib/serviceradar/addons' >/dev/null 2>&1; then
        semanage fcontext -a -t bin_t '/usr/lib/serviceradar/addons(/.*)?' || true
    fi
    if ! semanage fcontext -l 2>/dev/null | grep -F '/var/lib/serviceradar/agent/addons' >/dev/null 2>&1; then
        semanage fcontext -a -t bin_t '/var/lib/serviceradar/agent/addons(/.*)?' || true
    fi
fi
if command -v restorecon >/dev/null 2>&1; then
    restorecon -Rv /usr/lib/serviceradar/addons >/dev/null 2>&1 || true
fi

# netprobe is no longer shipped by the base agent package: its binary and the
# cap_net_raw,cap_bpf,cap_perfmon setcap step moved into the netprobe add-on
# delivery path (migrate-netprobe-to-native-addon §1.4). The root-owned
# setuid agent-updater applies those file capabilities to the privileged
# add-on binary per the add-on assignment's os_capabilities, not here.

# The service runs build/packaging/agent/bin/serviceradar-agent as the
# serviceradar user. That launcher validates the root-owned package seed, then
# initializes or refreshes the writable runtime and current link without a
# privileged process following paths controlled by the service account.

# Reload systemd and manage service
systemctl daemon-reload
systemctl enable serviceradar-agent
if [ -f /etc/serviceradar/agent.json ] && \
   [ -f /etc/serviceradar/certs/component.pem ] && \
   [ -f /etc/serviceradar/certs/component-key.pem ] && \
   [ -f /etc/serviceradar/certs/ca-chain.pem ]; then
    systemctl restart serviceradar-agent || {
        echo "Failed to start serviceradar-agent service. Check logs with: journalctl -xeu serviceradar-agent"
        exit 1
    }
else
    echo "Skipping serviceradar-agent start: enrollment assets not found. Run srctl enroll, then: systemctl restart serviceradar-agent"
fi
