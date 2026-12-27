#!/bin/bash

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
    mkdir -p "$1"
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
in_dir /var/lib/serviceradar/faker chmod 755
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