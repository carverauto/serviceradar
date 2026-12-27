#!/bin/sh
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

# Without a mode argument, group and others lose write access while the directory is
# locked, and what they had is saved. restore_saved_modes gives it back, children
# first; it also runs when the script stops early. The scanner add-on's unit sets 2770
# on the endpoint-inventory directories. Its setgid bit is not touched here. A mode
# that could not be given back stays saved, so that the EXIT trap tries again.
saved_modes=""
restore_saved_modes() {
    pending_modes=""
    for entry in $saved_modes; do
        if ! in_dir "${entry#*:}" chmod "${entry%%:*}"; then
            pending_modes="$pending_modes $entry"
        fi
    done
    saved_modes="$pending_modes"
    [ -z "$saved_modes" ]
}
trap 'restore_saved_modes || exit 1' EXIT
trap 'exit 1' HUP INT TERM

# systemd gives a directory that a unit lists in StateDirectory= back to its owner
# when the unit starts, which can happen while this script runs. A lock on a parent is
# therefore not enough to rely on a path below it. Each directory is created from
# inside its parent and changed from inside itself, through in_dir. Only root can change
# what holds the two shared directories, so those are created by path.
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
    case "$dir" in
        /var/lib/serviceradar | /etc/serviceradar) mkdir -p "$dir" ;;
        # The "." that in_dir adds exists already.
        *) in_dir "${dir%/*}" mkdir -p "${dir##*/}" ;;
    esac
    if [ -z "$mode" ]; then
        saved_mode="$(shared_write_access "$dir")"
        saved_modes="$saved_mode:$dir $saved_modes"
    fi
    in_dir "$dir" chown root:root
    in_dir "$dir" chmod "${mode:-go-w}"
}

own_runtime_dir() {
    in_dir "$1" chown serviceradar:serviceradar
    in_dir "$1" chmod "$2"
}

# Runs inside versions/seed-installed.
remove_partial_seed() {
    rm -f ./serviceradar-agent.new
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
in_dir /var/lib/serviceradar/agent/versions/seed-installed remove_partial_seed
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
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory/spool
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory/cache
lock_runtime_dir /var/lib/serviceradar/endpoint-inventory/tmp
restore_saved_modes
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
lock_runtime_dir /etc/serviceradar/checkers/sweep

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
    in_dir /etc/serviceradar/host-trust chown root:root
    in_dir /etc/serviceradar/host-trust chmod 0755
fi
restore_saved_modes
chown -h -R serviceradar:serviceradar /etc/serviceradar/checkers
chown -h -R serviceradar:serviceradar /etc/serviceradar/sidecars
in_dir /etc/serviceradar chmod 755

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
