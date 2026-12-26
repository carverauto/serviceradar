#!/usr/bin/env bash
# Runs package post-install scripts, one RPM scriptlet and the netprobe unit's
# directory setup in a scratch root. Each must refuse a symbolic link at a path
# it prepares, leave the link's target alone, and otherwise end with the
# documented modes.
set -euo pipefail

bumblebee_postinstall="$1"
template_postinstall="$2"
faker_postinstall="$3"
flow_postinstall="$4"
log_postinstall="$5"
profiler_postinstall="$6"
trapd_postinstall="$7"
nats_spec="$8"
netprobe_unit="$9"

test_root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/postinstall_links.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

runner_uid="$(id -u)"
runner_gid="$(id -g)"
service_uid="$runner_uid"
service_gid="$runner_gid"
if [[ "$runner_uid" == 0 ]]; then
    service_uid=65534
    service_gid=65534
fi

fail() {
    echo "$1" >&2
    cat "$test_root/install.log" >&2
    exit 1
}

# Prints the root commands of an installer as a shell script.
installer_body() {
    case "$1" in
        *.spec)
            awk '/^%post$/ { active=1; next } /^%/ { if ($1 !~ /^%systemd_/) active=0; next } active' "$1"
            ;;
        *.service)
            echo 'set -e'
            awk '{ if (sub(/\\$/, "")) printf "%s", $0; else print }' "$1" |
                sed -n -e '/\/sys\/fs\/bpf/d' -e 's/^ExecStartPre=+//p' | sed -e 's/\$\$/$/g'
            ;;
        *)
            cat "$1"
            ;;
    esac
}

prepare_root() {
    rm -rf "${test_root:?}"/*
    mkdir -p "$test_root/bin" "$test_root/etc/serviceradar/certs" "$test_root/run" \
        "$test_root/var/lib/serviceradar" "$test_root/usr/bin" \
        "$test_root/usr/local/bin" "$test_root/outside"
    for command in getent useradd groupadd usermod systemctl setcap restorecon; do
        printf '#!/bin/sh\nexit 0\n' > "$test_root/bin/$command"
    done
    printf '#!/bin/sh\necho Disabled\n' > "$test_root/bin/getenforce"
    chmod +x "$test_root/bin"/*
    touch "$test_root/usr/bin/nats-server"
    for name in flow-collector log-collector profiler trapd; do
        touch "$test_root/usr/local/bin/serviceradar-$name"
    done
    for name in bumblebee-scan.json serviceradar-addon-example.json flow-collector.json \
        log-collector.toml profiler.toml trapd.json; do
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

run_installer() {
    installer_body "$1" | sed -E \
        -e "s#/(var/lib|var/log|etc)/(serviceradar|nats)#$test_root/\1/\2#g" \
        -e "s#/run/serviceradar#$test_root/run/serviceradar#g" \
        -e "s#/usr/local/bin/#$test_root/usr/local/bin/#g" \
        -e "s#/usr/bin/nats-server#$test_root/usr/bin/nats-server#g" \
        -e "s#/usr/bin/install#install#g" \
        -e "s#-o serviceradar -g serviceradar#-o $service_uid -g $service_gid#g" \
        -e "s#-o root -g serviceradar#-o $runner_uid -g $service_gid#g" \
        -e "s#serviceradar:serviceradar#$service_uid:$service_gid#g" \
        -e "s#nats:nats#$service_uid:$service_gid#g" \
        -e "s#root:serviceradar#$runner_uid:$service_gid#g" \
        -e "s#root:root#$runner_uid:$runner_gid#g" \
        > "$test_root/installer"
    local shell=sh
    if [[ "$(head -n 1 "$1")" == '#!/bin/bash' ]]; then
        shell=bash
    fi
    PATH="$test_root/bin:$PATH" "$shell" "$test_root/installer" 1 > "$test_root/install.log" 2>&1
}

describe() {
    stat -c '%u:%g:%a' "$1"
}

# check_installer INSTALLER OWNER:PATH:MODE...
# OWNER is "service" for the service account, "root" for root with its group, or
# "unchanged" when the installer only sets the mode.
check_installer() {
    local installer="$1" spec owner rest path mode target parent parent_before
    shift

    prepare_root
    run_installer "$installer" || fail "$installer failed on a clean host"
    for spec in "$@"; do
        owner="${spec%%:*}" rest="${spec#*:}"
        path="$test_root${rest%:*}" mode="${rest##*:}"
        case "$owner" in
            service) owner="$service_uid:$service_gid" ;;
            root) owner="$runner_uid:$service_gid" ;;
            unchanged) owner="$runner_uid:$runner_gid" ;;
        esac
        [[ ! -L "$path" && "$(describe "$path")" == "$owner:$mode" ]] ||
            fail "$installer left $path as $(describe "$path"), want $owner:$mode"
    done
    for parent in etc/serviceradar var/lib/serviceradar; do
        [[ "$(describe "$test_root/$parent")" == "$service_uid:$service_gid:755" ]] ||
            fail "$installer changed the shared directory /$parent"
    done

    for spec in "$@"; do
        rest="${spec#*:}"
        path="$test_root${rest%:*}"
        prepare_root
        target="$test_root/outside"
        if [[ -f "$path" ]]; then
            target="$test_root/outside/sentinel"
        fi
        rm -rf "$path"
        mkdir -p "$(dirname "$path")"
        ln -s "$target" "$path"
        parent="$test_root/etc/serviceradar"
        if [[ "$path" == "$test_root/var/lib/"* ]]; then
            parent="$test_root/var/lib/serviceradar"
        fi
        parent_before="$(describe "$parent")"
        if run_installer "$installer"; then
            fail "$installer accepted a symlink at $path"
        fi
        if [[ "$(describe "$test_root/outside")" != "$runner_uid:$runner_gid:700" ]] ||
            [[ "$(describe "$test_root/outside/sentinel")" != "$runner_uid:$runner_gid:600" ]] ||
            [[ "$(ls -A "$test_root/outside")" != sentinel ]] ||
            [[ "$(cat "$test_root/outside/sentinel")" != protected ]]; then
            fail "$installer changed the target of the symlink at $path"
        fi
        grep -q 'refusing symlinked' "$test_root/install.log" ||
            fail "$installer failed at $path for another reason"
        [[ "$(describe "$parent")" == "$parent_before" ]] ||
            fail "$installer did not give $parent back after refusing $path"
    done
}

# While the service account can write to a shared directory it can replace the
# entries in it, so an installer may only change paths below one while the
# directory is closed to that account. The shared directories start out
# group-writable, and stand-ins for the commands that change paths note each use
# below a directory that still is.
check_shared_dirs_held() {
    local installer="$1" etc_mode="$2" command
    prepare_root
    chmod 0775 "$test_root/etc/serviceradar" "$test_root/var/lib/serviceradar"
    for command in chown chmod mkdir install; do
        cat > "$test_root/bin/$command" <<EOF
#!/usr/bin/env bash
for arg; do
    for shared in "$test_root/etc/serviceradar" "$test_root/var/lib/serviceradar"; do
        if [[ "\$arg" == "\$shared"/* && "\$(stat -c '%a' "\$shared")" == 775 ]]; then
            echo "$command \$arg" >> "$test_root/unheld.log"
        fi
    done
done
exec "$(command -v "$command")" "\$@"
EOF
    done
    chmod +x "$test_root/bin"/*
    run_installer "$installer" || fail "$installer failed with group-writable shared directories"
    if [[ -e "$test_root/unheld.log" ]]; then
        cat "$test_root/unheld.log" >&2
        fail "$installer changed paths the service account could replace"
    fi
    [[ "$(describe "$test_root/etc/serviceradar")" == "$service_uid:$service_gid:$etc_mode" ]] ||
        fail "$installer did not give /etc/serviceradar back"
    [[ "$(describe "$test_root/var/lib/serviceradar")" == "$service_uid:$service_gid:775" ]] ||
        fail "$installer did not give /var/lib/serviceradar back"
}

# These two leave the shared directory open and work on the directory they are
# in. Put a link at its path just before each change: the target must not change.
check_replaced_directory() {
    local installer="$1" path="$test_root$2" command
    prepare_root
    mkdir -p "$path"
    for command in chown chmod; do
        cat > "$test_root/bin/$command" <<EOF
#!/usr/bin/env bash
if [[ . -ef "$path" || "\${!#}" == "$path"* ]] && [[ ! -L "$path" ]]; then
    mv "$path" "$test_root/moved"
    ln -s "$test_root/outside" "$path"
fi
exec "$(command -v "$command")" "\$@"
EOF
    done
    chmod +x "$test_root/bin"/*
    run_installer "$installer" || fail "$installer failed when $path was replaced"
    [[ -L "$path" ]] || fail "$installer never changed $path"
    [[ "$(describe "$test_root/outside")" == "$runner_uid:$runner_gid:700" ]] ||
        fail "$installer followed the link that replaced $path"
}

bumblebee=/var/lib/serviceradar/bumblebee
check_installer "$bumblebee_postinstall" \
    "root:$bumblebee:770" "root:$bumblebee/cache:770" "root:$bumblebee/catalog:770" \
    "root:$bumblebee/profile:770" "root:$bumblebee/spool:750" \
    "root:$bumblebee/spool/runs:750" "root:$bumblebee/tmp:770" \
    root:/etc/serviceradar/bumblebee-scan.json:640
check_shared_dirs_held "$bumblebee_postinstall" 755

check_installer "$template_postinstall" \
    root:/var/lib/serviceradar/example-addon:750 \
    root:/var/lib/serviceradar/example-addon/spool:750 \
    root:/etc/serviceradar/serviceradar-addon-example.json:640
check_shared_dirs_held "$template_postinstall" 755

check_installer "$faker_postinstall" service:/var/lib/serviceradar/faker:755
check_shared_dirs_held "$faker_postinstall" 775

check_installer "$flow_postinstall" service:/etc/serviceradar/flow-collector.json:644
check_shared_dirs_held "$flow_postinstall" 775

check_installer "$log_postinstall" service:/etc/serviceradar/log-collector.toml:644
check_shared_dirs_held "$log_postinstall" 775

check_installer "$profiler_postinstall" service:/etc/serviceradar/profiler.toml:644
check_shared_dirs_held "$profiler_postinstall" 775

check_installer "$trapd_postinstall" service:/etc/serviceradar/trapd.json:644
check_shared_dirs_held "$trapd_postinstall" 775

check_installer "$nats_spec" unchanged:/etc/serviceradar/certs:750
check_replaced_directory "$nats_spec" /etc/serviceradar/certs

check_installer "$netprobe_unit" \
    service:/run/serviceradar/netprobe:750 service:/var/lib/serviceradar/netprobe:750
for dir in /run/serviceradar/netprobe /var/lib/serviceradar/netprobe; do
    check_replaced_directory "$netprobe_unit" "$dir"
done
