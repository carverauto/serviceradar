#!/bin/sh
set -e

postinstall_root="${SERVICERADAR_POSTINSTALL_ROOT:-}"

root_path() {
    printf '%s%s' "$postinstall_root" "$1"
}

serviceradar_etc_dir="$(root_path /etc/serviceradar)"

# What /var/lib, /var/log and /etc resolve to is trusted: only root can change it, and
# root may have made one of them, or /var, a link. It is resolved once, here. The rest
# of a path is not trusted, because the nats or the serviceradar account may be able to
# replace entries there, so in_dir compares it literally. Under another root these
# directories may not exist yet.
real_path() {
    mkdir -p "$1"
    (cd -P "$1" && /bin/pwd -P)
}
real_lib_dir="$(real_path "$(root_path /var/lib)")/nats"
real_log_dir="$(real_path "$(root_path /var/log)")/nats"
real_config_dir="$(real_path "$(root_path /etc)")/serviceradar"

# in_dir DIR COMMAND...
# Run COMMAND on ".", from inside DIR, if the shell really is in DIR and not in the
# target of a link. Whatever happens to the path afterwards, the command reaches that
# directory. /bin/pwd asks the kernel where the shell is. The builtin is not used,
# because in bash it answers from the path name that cd was given.
in_dir() (
    dir="$1"
    shift
    case "$dir" in
        /var/lib/nats*) expected="$real_lib_dir${dir#/var/lib/nats}" ;;
        /var/log/nats*) expected="$real_log_dir${dir#/var/log/nats}" ;;
        /etc/serviceradar*) expected="$real_config_dir${dir#/etc/serviceradar}" ;;
        *)
            echo "Error: $dir is not in a prepared directory" >&2
            exit 1
            ;;
    esac
    cd -P "$postinstall_root$dir" || exit 1
    if [ "$(/bin/pwd -P)" != "$expected" ]; then
        echo "Error: refusing symlinked $dir" >&2
        exit 1
    fi
    "$@" .
)

# Under another root the accounts may not exist, and no owner is changed.
set_nats_owner() {
    [ -n "$postinstall_root" ] || in_dir "$2" chown "$1"
}

# exact_mode MODE .
# chmod keeps the set-user-ID and set-group-ID bits of a directory for a numeric mode.
exact_mode() {
    chmod "$1" "$2" && chmod ug-s "$2"
}

# hold_nats_dir DIR MODE
# The nats account owns /var/lib/nats and /var/log/nats, and a server that uses them
# may be running. Hold each as root while entries in it change, then give it to nats
# with mode 750, also when this script stops early. MODE is the mode meanwhile. It is
# set before the owner changes, so that the server can reach its store all the time,
# and again after that, because until then the nats account can change it.
held_nats_dirs=""
hold_nats_dir() {
    if [ -L "$postinstall_root$1" ]; then
        echo "Error: refusing symlinked $1" >&2
        exit 1
    fi
    mkdir -p "$postinstall_root$1"
    held_nats_dirs="$1 $held_nats_dirs"
    in_dir "$1" exact_mode "$2"
    set_nats_owner root:root "$1"
    in_dir "$1" exact_mode "$2"
}

# A directory stays held until it has been given to nats, so that the EXIT trap tries
# again.
release_nats_dirs() {
    pending_nats_dirs=""
    for nats_dir in $held_nats_dirs; do
        if ! { set_nats_owner nats:serviceradar "$nats_dir" && in_dir "$nats_dir" exact_mode 750; }; then
            pending_nats_dirs="$pending_nats_dirs $nats_dir"
        fi
    done
    held_nats_dirs="$pending_nats_dirs"
    [ -z "$held_nats_dirs" ]
}
trap 'release_nats_dirs || exit 1' EXIT
trap 'exit 1' HUP INT TERM

# Runs inside /var/log/nats. With noclobber a file is only created if nothing has its
# name, so an existing log is not truncated and a link is not followed.
prepare_nats_logs() {
    for nats_log in nats.log nats-error.log; do
        if [ -L "$nats_log" ]; then
            echo "Error: refusing symlinked /var/log/nats/$nats_log" >&2
            exit 1
        fi
        if [ -e "$nats_log" ] && [ ! -f "$nats_log" ]; then
            echo "Error: refusing /var/log/nats/$nats_log, which is not a regular file" >&2
            exit 1
        fi
        [ -e "$nats_log" ] || (set -C && : > "$nats_log") || exit 1
        [ -n "$postinstall_root" ] || chown -h nats:serviceradar "$nats_log" || exit 1
        chmod 640 "$nats_log" || exit 1
    done
}

validate_partition_id() {
    case "$1" in
        ""|*[!A-Za-z0-9_.-]*)
            echo "Error: SERVICERADAR_OTX_PARTITION must match [A-Za-z0-9_.-]+" >&2
            return 1
            ;;
    esac
}

# Create serviceradar group if it doesn't exist
if [ -z "$postinstall_root" ]; then
    if ! getent group serviceradar >/dev/null; then
        groupadd --system serviceradar
    fi

    # Create serviceradar user if it doesn't exist
    if ! id -u serviceradar >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin -g serviceradar serviceradar
    fi

    # Create NATS user if it doesn't exist
    if ! id -u nats >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin -g serviceradar nats
    fi
fi

# Older packages made this shared configuration directory service-owned.
# Repair the directory itself without changing ownership of any package's files.
if [ -L "$serviceradar_etc_dir" ]; then
    echo "Error: refusing symlinked $serviceradar_etc_dir" >&2
    exit 1
fi
if [ -d "$serviceradar_etc_dir" ]; then
    if [ -z "$postinstall_root" ]; then
        in_dir /etc/serviceradar chown root:root
    fi
    in_dir /etc/serviceradar chmod 755
fi

# nats-server runs as the nats user and writes its JetStream store and its log
# file. The package ships these directories root-owned, and systemd creates the
# unit's two log files as root on first start, so without this the server
# cannot open its log and the service restarts forever.
hold_nats_dir /var/lib/nats 711
if [ -L "$postinstall_root/var/lib/nats/jetstream" ]; then
    echo "Error: refusing symlinked /var/lib/nats/jetstream" >&2
    exit 1
fi
mkdir -p "$postinstall_root/var/lib/nats/jetstream"
set_nats_owner nats:serviceradar /var/lib/nats/jetstream
in_dir /var/lib/nats/jetstream exact_mode 750
hold_nats_dir /var/log/nats 750
in_dir /var/log/nats prepare_nats_logs
# What the package prepares has its owner by now. The rest is the server's own files,
# and a server that runs can remove one while chown walks the tree, which makes chown
# fail. That must not stop an upgrade.
if [ -z "$postinstall_root" ]; then
    chown -h -R nats:serviceradar /var/lib/nats /var/log/nats ||
        echo "Warning: could not change the owner of every file of the NATS server" >&2
fi
release_nats_dirs

# Render the partition_id placeholder in the NATS server / cloud-template
# configs (B-5 sub-issue 2). The literal token `__SERVICERADAR_PARTITION_ID__`
# is emitted by the shipped conf templates; it MUST be substituted with the
# partition_id of this deployment so the core user's PublishAllow scopes
# `flow.attributed.<partition_id>` correctly (the deny-wildcard on
# `flow.attributed.>` is a fail-safe ceiling that requires the per-partition
# allow to be in place to permit any publish at all).
#
# Source of truth: SERVICERADAR_OTX_PARTITION. We honor either an exported
# env var (set by the installer / config-management tool) or a sysconfig-
# style assignment in /etc/serviceradar/nats.env. This matches the
# `EnvironmentFile=-/etc/serviceradar/*.env` convention used by every other
# ServiceRadar systemd unit (core-elx, agent-gateway, etc.). The
# value defaults to "default" — the same fallback used by
# elixir/serviceradar_core/config/runtime.exs and go/pkg/cli/nats_bootstrap.go.
#
# We use `sed` rather than envsubst (which lives in gettext-base /
# gettext-envsubst and would add a package dep) because the placeholder is
# a single literal token chosen to be sed-safe. The rendered file is written
# through the existing inode so /etc/nats/nats-server.conf keeps its package
# config(noreplace) ownership and mode. The `grep -q` guard makes
# substitution idempotent: once the placeholder is gone, re-runs (e.g. apt
# reinstall) are no-ops and will not clobber a rendered file.
nats_env="$serviceradar_etc_dir/nats.env"
if [ -L "$nats_env" ]; then
    echo "Error: refusing symlinked $nats_env" >&2
    exit 1
fi
if [ -f "$nats_env" ]; then
    if ! file_partition="$(awk '
        function trim(value) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            return value
        }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            if (line == "" || line ~ /^#/) next
            sub(/^export[[:space:]]+/, "", line)
            if (line ~ /^SERVICERADAR_OTX_PARTITION[[:space:]]*=/) {
                count++
                sub(/^SERVICERADAR_OTX_PARTITION[[:space:]]*=[[:space:]]*/, "", line)
                value = trim(line)
                first = substr(value, 1, 1)
                last = substr(value, length(value), 1)
                if ((first == "\"" && last == "\"") || (first == "\047" && last == "\047")) {
                    value = substr(value, 2, length(value) - 2)
                } else if (first == "\"" || last == "\"" || first == "\047" || last == "\047") {
                    invalid = 1
                }
                partition = value
            } else if (line ~ /^SERVICERADAR_OTX_PARTITION([[:space:]]|$)/) {
                invalid = 1
            }
        }
        END {
            if (count > 1 || invalid) exit 1
            if (count == 1) print partition
        }
    ' "$nats_env")"; then
        echo "Error: invalid SERVICERADAR_OTX_PARTITION assignment in $nats_env" >&2
        exit 1
    fi
    if [ -n "$file_partition" ]; then
        SERVICERADAR_OTX_PARTITION="$file_partition"
    elif grep -Eq '^[[:space:]]*(export[[:space:]]+)?SERVICERADAR_OTX_PARTITION[[:space:]]*=' "$nats_env"; then
        SERVICERADAR_OTX_PARTITION=""
    fi
fi
: "${SERVICERADAR_OTX_PARTITION:=default}"
validate_partition_id "$SERVICERADAR_OTX_PARTITION"
for nats_conf in "$(root_path /etc/nats/nats-server.conf)" "$(root_path /etc/nats/templates/nats-cloud.conf)"; do
    if [ -f "$nats_conf" ] && grep -q '__SERVICERADAR_PARTITION_ID__' "$nats_conf"; then
        tmp_conf="${nats_conf}.tmp.$$"
        sed "s|__SERVICERADAR_PARTITION_ID__|${SERVICERADAR_OTX_PARTITION}|g" "$nats_conf" > "$tmp_conf"
        cat "$tmp_conf" > "$nats_conf"
        rm -f "$tmp_conf"
    fi
done

# Only try to manage service if it exists
if [ -z "$postinstall_root" ] && [ -f "/lib/systemd/system/serviceradar-${component_dir}.service" ]; then
    # Reload systemd
    systemctl daemon-reload

    # Enable and start service
    systemctl enable "serviceradar-${component_dir}"
    systemctl start "serviceradar-${component_dir}"
fi
