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
            in_dir "$1" chmod "$2"
            in_dir "$1" chmod ug-s
        fi
    fi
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

# Create a state directory, or take over an existing one, as root. Lock parents
# before children, and set the final owner and mode children first. A unit start can
# give a parent back to its owner meanwhile, so each directory is created from inside
# its parent. The "." that in_dir adds exists already.
lock_state_dir() {
    if [ -L "$1" ]; then
        echo "Error: refusing symlinked $1" >&2
        exit 1
    fi
    in_dir "${1%/*}" mkdir -p "${1##*/}"
    in_dir "$1" chown root:root
    in_dir "$1" chmod go-w
}

set_state_dir() {
    in_dir "$1" chown root:serviceradar
    in_dir "$1" chmod "$2"
    in_dir "$1" chmod ug-s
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
