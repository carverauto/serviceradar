#!/usr/bin/env bash
# Runs package post-install scripts, RPM scriptlets and the directory setup of add-on
# units in a scratch root, and checks what they leave behind. A test sources
# postinstall_test_helpers.sh and then this file.

scratch="$(mktemp -d "${TEST_TMPDIR:-/tmp}/postinstall.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
scratch="$(cd -P "$scratch" && pwd)"
test_root="$scratch/root"
umask 022

runner_uid="$(id -u)"
runner_gid="$(id -g)"
service_uid="$runner_uid"
service_gid="$runner_gid"
if [[ "$runner_uid" == 0 ]]; then
    service_uid=65534
    service_gid=65534
fi

# What the accounts become in an installer; run_recorded uses the tokens instead.
root_owner="$runner_uid:$runner_gid"
service_owner="$service_uid:$service_gid"
rootgroup_owner="$runner_uid:$service_gid"
nats_owner="$service_owner"
natsgroup_owner="$service_owner"

# The shells that run a /bin/sh installer: bash called as sh on RHEL and its
# relatives, dash on Debian and Ubuntu.
mkdir "$scratch/shells"
ln -s "$(command -v bash)" "$scratch/shells/sh"
sh_shells=("$scratch/shells/sh")
if command -v dash > /dev/null; then
    sh_shells+=("$(command -v dash)")
else
    echo "dash is not installed; its cases do not run"
fi

shell_name() {
    if [[ "$1" == "$scratch/shells/sh" ]]; then echo "bash as sh"; else basename "$1"; fi
}

fail() {
    echo "$1" >&2
    [[ -z "${run_shell:-}" ]] || echo "shell: $(shell_name "$run_shell")" >&2
    local log
    for log in install landed; do
        [[ ! -e "$test_root/$log.log" ]] || cat "$test_root/$log.log" >&2
    done
    exit 1
}

# Prints the root commands of an installer as a shell script. The setup command of a
# unit runs with run_shell in place of /bin/sh.
installer_body() {
    case "$1" in
        *.spec)
            awk '/^%post$/ { active=1; next } /^%/ { if ($1 !~ /^%systemd_/) active=0; next } active' "$1"
            ;;
        *.service)
            echo 'set -e'
            awk '{ if (sub(/\\$/, "")) printf "%s", $0; else print }' "$1" |
                sed -n -e '/\/sys\/fs\/bpf/d' -e 's/^ExecStartPre=+//p' |
                sed -e 's/\$\$/$/g' -e "s#^/bin/sh #${run_shell:-/bin/sh} #"
            ;;
        *)
            cat "$1"
            ;;
    esac
}

prepare_root() {
    local command name
    rm -rf "${scratch:?}/root"
    mkdir -p "$test_root/bin" "$test_root/etc/serviceradar/certs" "$test_root/run" \
        "$test_root/var/lib/serviceradar" "$test_root/var/log" "$test_root/usr/bin" \
        "$test_root/usr/local/bin" "$test_root/usr/local/lib/serviceradar/bin" \
        "$test_root/outside"
    for command in getent useradd groupadd usermod systemctl setcap restorecon semanage; do
        printf '#!/bin/sh\nexit 0\n' > "$test_root/bin/$command"
    done
    printf '#!/bin/sh\necho Disabled\n' > "$test_root/bin/getenforce"
    chmod +x "$test_root/bin"/*
    write_landing_guard chown
    write_landing_guard chmod
    write_entered_pwd
    touch "$test_root/usr/bin/nats-server"
    for name in flow-collector log-collector profiler trapd; do
        touch "$test_root/usr/local/bin/serviceradar-$name"
    done
    for name in bumblebee-scan addon-example; do
        printf '#!/bin/sh\nexit 0\n' > "$test_root/usr/local/lib/serviceradar/bin/serviceradar-$name"
        chmod 0700 "$test_root/usr/local/lib/serviceradar/bin/serviceradar-$name"
    done
    for name in bumblebee-scan.json serviceradar-addon-example.json flow-collector.json \
        flowgger.toml log-collector.toml otel.toml profiler.toml trapd.json; do
        touch "$test_root/etc/serviceradar/$name"
    done
    chmod 0755 "$test_root/etc/serviceradar" "$test_root/var/lib/serviceradar"
    chmod 0700 "$test_root/etc/serviceradar/certs"
    chown "$service_uid:$service_gid" "$test_root/etc/serviceradar" "$test_root/var/lib/serviceradar"
    printf 'protected\n' > "$test_root/outside/sentinel"
    chmod 0600 "$test_root/outside/sentinel"
    chmod 0700 "$test_root/outside"
    # A temporary directory can hand its own group to what is created in it.
    chown -R "$runner_uid:$runner_gid" "$test_root/outside" "$test_root/etc/serviceradar/certs"
}

# run_installer INSTALLER [TRANSACTION]
# Runs it with the shell of its first line, or with run_shell. TRANSACTION is what
# rpm passes to a scriptlet: 1 for an install, 2 for an upgrade.
run_installer() {
    local shell="${run_shell:-sh}"
    installer_body "$1" | rewrite_trusted_parents | sed -E \
        -e "s#/(var/lib|var/log|etc)/(serviceradar|nats)#$test_root/\1/\2#g" \
        -e "s#/run/serviceradar#$test_root/run/serviceradar#g" \
        -e "s#/usr/local/#$test_root/usr/local/#g" \
        -e "s#/usr/lib/serviceradar#$test_root/usr/lib/serviceradar#g" \
        -e "s#/usr/bin/nats-server#$test_root/usr/bin/nats-server#g" \
        -e "s#/usr/bin/install#install#g" \
        -e "s#-o serviceradar -g serviceradar#-o ${service_owner%%:*} -g ${service_owner#*:}#g" \
        -e "s#serviceradar:serviceradar#$service_owner#g" \
        -e "s#nats:nats#$nats_owner#g" \
        -e "s#nats:serviceradar#$natsgroup_owner#g" \
        -e "s#root:serviceradar#$rootgroup_owner#g" \
        -e "s#root:root#$root_owner#g" \
        > "$test_root/installer"
    if [[ "$(head -n 1 "$1")" == '#!/bin/bash' ]]; then
        shell=bash
    fi
    # The installer keeps the process id that is written down before it.
    PATH="$test_root/bin:$PATH" "$shell" -c 'echo "$$" > "$1.pid" && exec "$0" "$1" "$2"' \
        "$shell" "$test_root/installer" "${2:-1}" > "$test_root/install.log" 2>&1
}

# Runs an installer in a root from prepare_recorded_root, with tokens for the accounts.
run_recorded() {
    root_owner="$root_token" service_owner="$service_token" rootgroup_owner="$rootgroup_token" \
        nats_owner="$nats_token" natsgroup_owner="$natsgroup_token" run_installer "$@"
}

describe() {
    stat -c '%u:%g:%a' "$1"
}

outside_unchanged() {
    [[ ! -e "$test_root/landed.log" ]] &&
        [[ "$(describe "$test_root/outside")" == "$runner_uid:$runner_gid:700" ]] &&
        [[ "$(describe "$test_root/outside/sentinel")" == "$runner_uid:$runner_gid:600" ]] &&
        [[ "$(ls -A "$test_root/outside")" == sentinel ]] &&
        [[ "$(cat "$test_root/outside/sentinel")" == protected ]]
}

# Prints the owner that the runner can really set for a token.
real_owner() {
    case "$1" in
        "$root_token") echo "$root_real" ;;
        "$service_token" | "$nats_token" | "$natsgroup_token") echo "$service_real" ;;
        "$rootgroup_token") echo "$rootgroup_real" ;;
        *) echo "$1" ;;
    esac
}

# note_change NAME PATH RECURSIVE
# Notes a change below one of held_roots while the directory that holds PATH was not
# first given to root and closed to others.
note_change() {
    local shared dir
    for shared in $held_roots; do
        shared="$test_root/$shared"
        if [[ "$2" == "$shared"/* ]]; then
            dir="$(dirname "$2")"
        elif [[ "$2" == "$shared" && -n "$3" ]]; then
            dir="$2"
        else
            continue
        fi
        if [[ "$(last_owner "$dir")" != "$root_token" ]] ||
            (( 0$(stat -c '%a' "$dir") & 022 )); then
            echo "$1 $2" >> "$test_root/unheld.log"
        fi
    done
}

# path_command NAME REAL ARGUMENT...
# Stands in for a command that changes paths, then runs it. Notes the owner that each
# chown names, changes in a directory that root does not hold, changes outside the
# scratch root, and an owner or mode that is set on a prepared directory by its path:
# the entry can be exchanged before such a command starts. It can also fail, or send
# TERM to the installer, at a chosen operand, and fail or send TERM only for a chosen
# owner or mode. With signal_after=1 the TERM follows the command, which succeeds.
# With fail_once=1 only the first matching call fails.
path_command() {
    local name="$1" real="$2" arg path="" owner="" recursive="" nofollow="" next="" watched
    local signal=""
    local -a args=() operands=()
    shift 2
    echo "$name $*" >> "$test_root/commands.log"
    for watched in ${watched_dirs:-}; do
        echo "$watched $(last_owner "$watched") $(stat -c '%a' "$watched")" >> "$test_root/watched.log"
    done
    for arg; do
        [[ "$arg" != -*R* ]] || recursive=recursive
        [[ "$arg" != -*h* ]] || nofollow=1
        [[ "$arg" == -* ]] || operands+=("$arg")
        if [[ "$name" == install ]]; then
            case "$next" in
                -o) owner="$arg" arg="$(real_owner "$arg:$arg")" arg="${arg%%:*}" ;;
                -g) owner="$owner:$arg" arg="$(real_owner "$arg:$arg")" arg="${arg#*:}" ;;
            esac
            next="$arg"
        elif [[ "$name" == chown ]]; then
            arg="$(real_owner "$arg")"
        fi
        args+=("$arg")
    done
    case "$name" in
        chown | chmod)
            note_landing "$name" "$@"
            # The first operand is the owner or the mode.
            owner="${operands[0]}"
            operands=("${operands[@]:1}")
            ;;
        install) operands=("${!#}") nofollow=1 ;;
        find) recursive=recursive ;;
    esac
    for arg in "${operands[@]}"; do
        path="$arg"
        case "$arg" in
            .) path="$PWD" ;;
            /*)
                [[ "$arg" == "$test_root"/* ]] || echo "$name $arg" >> "$test_root/outside.log"
                if [[ "$name" == ch* && -z "$recursive" && -d "$arg" ]] &&
                    [[ "$arg" =~ ^"$test_root"/(etc/serviceradar|var/lib/serviceradar|var/(lib|log)/nats)(/|$) ]]; then
                    echo "$name $arg" >> "$test_root/bypath.log"
                fi
                ;;
            *) [[ "$name" != ch* && "$name" != mkdir ]] || path="$PWD/$arg" ;;
        esac
        note_change "$name" "$path" "$recursive"
        if [[ "$name" == "${signal_command:-}" && "$path" == "${signal_operand:-}" &&
            "$owner" == "${signal_argument:-$owner}" ]]; then
            signal=1
        fi
        case "$name" in
            chown | install)
                if [[ -n "$nofollow" || "$arg" == . ]]; then
                    echo "$owner $path $recursive"
                else
                    echo "follows-links:$owner $path $recursive"
                fi
                ;;
        esac
    done >> "$test_root/owners.log"
    if [[ -n "$signal" ]]; then
        if [[ -n "${signal_after:-}" ]]; then
            "$real" "${args[@]}" || exit
        fi
        touch "$test_root/signalled"
        kill -TERM "$(cat "$test_root/installer.pid")"
        [[ -z "${signal_after:-}" ]] || exit 0
    fi
    if [[ "$name" == "${fail_command:-}" && "$path" == "${fail_operand:-}" &&
        "$owner" == "${fail_argument:-$owner}" ]] &&
        [[ -z "${fail_once:-}" || ! -e "$test_root/failed-once" ]]; then
        touch "$test_root/failed-once"
        exit 1
    fi
    exec "$real" "${args[@]}"
}

# Prepares a root with group-writable shared directories and the stand-ins, and then
# calls the function that prepare_tree names, for an installer that finds more.
prepare_recorded_root() {
    local command
    prepare_root
    touch "$test_root/etc/serviceradar/certs/entry.pem" "$test_root/owners.log"
    chmod 0775 "$test_root/etc/serviceradar" "$test_root/etc/serviceradar/certs" \
        "$test_root/var/lib/serviceradar"
    for command in chown chmod mkdir install find; do
        {
            echo '#!/usr/bin/env bash'
            printf '%s=%q\n' test_root "$test_root" root_token "$root_token" \
                service_token "$service_token" rootgroup_token "$rootgroup_token" \
                nats_token "$nats_token" natsgroup_token "$natsgroup_token" \
                root_real "$root_owner" service_real "$service_owner" \
                rootgroup_real "$rootgroup_owner" \
                held_roots "${held_roots:-etc/serviceradar var/lib/serviceradar}"
            declare -f last_owner landing_target note_landing real_owner note_change path_command
            printf 'path_command %q %q "$@"\n' "$command" "$(command -v "$command")"
        } > "$test_root/bin/$command"
    done
    chmod +x "$test_root/bin"/*
    [[ -z "${prepare_tree:-}" ]] || "$prepare_tree"
}

# Creates directories as an earlier version can have left them: open to a group.
make_open_dirs() {
    local dir
    for dir; do
        mkdir -p "$test_root$dir"
        chmod 0775 "$test_root$dir"
    done
}

# check_parent_restored INSTALLER PARENT [MODE]
# A held parent starts as the service account's with MODE, 775 unless given. stat
# reports that owner as numbers, which neither a token nor a fixed account name
# equals, so a restoration that names an account instead of the saved owner fails
# here.
check_parent_restored() {
    local installer="$1" parent="$2" mode="${3:-775}" owner
    owner="$(last_owner "$parent")"
    [[ "$owner" == "$service_uid:$service_gid" ]] ||
        fail "$installer gave $parent back to '${owner:-nobody}', want the saved $service_uid:$service_gid"
    [[ "$(describe "$parent")" == "$service_uid:$service_gid:$mode" ]] ||
        fail "$installer left $parent as $(describe "$parent"), want the saved mode $mode"
}

# shellcheck source=build/packaging/postinstall_installer_checks.sh
source "$(dirname "${BASH_SOURCE[0]}")/postinstall_installer_checks.sh"
