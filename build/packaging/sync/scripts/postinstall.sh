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

# The service account may own a shared directory and can then replace its entries.
# Hold it as root during setup. The saved owner and mode are for early exit
# only. A successful install hands the tree to the service account.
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

# release_shared_dir [OWNER MODE]
# Gives the held directory OWNER and MODE, or what it had when it was taken.
release_shared_dir() {
    [ -n "$held_dir" ] || return 0
    in_dir "$held_dir" chown "${1:-$held_owner}"
    in_dir "$held_dir" chmod "${2:-$held_mode}"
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
# still means the same file when its mode changes. Links are left alone. No unit
# lists /etc/serviceradar as its own, so the hold on it lasts as long as this script.
failed="$(find /etc/serviceradar -mindepth 1 -type d \( -exec chown -h root:root {} \; -exec chmod 755 {} \; -o -print -quit \))"
if [ -n "$failed" ]; then
    echo "Error: could not take over $failed" >&2
    exit 1
fi
find /etc/serviceradar -type f -exec chmod 755 {} +
chown -h -R serviceradar:serviceradar /etc/serviceradar
# The directory itself goes to the service account as well, whoever had it before.
release_shared_dir serviceradar:serviceradar 755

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
