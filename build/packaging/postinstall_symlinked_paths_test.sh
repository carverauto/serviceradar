#!/usr/bin/env bash
# Runs package post-install scripts, one RPM scriptlet and the directory setup of
# one add-on unit in a scratch root. Each must leave the target of a symbolic
# link alone, refuse a link at a path it prepares by name, and otherwise end with
# the documented modes.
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
datasvc_postinstall="${10}"
sync_postinstall="${11}"

test_root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/postinstall_links.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
test_root="$(cd -P "$test_root" && pwd)"

runner_uid="$(id -u)"
runner_gid="$(id -g)"
service_uid="$runner_uid"
service_gid="$runner_gid"
if [[ "$runner_uid" == 0 ]]; then
    service_uid=65534
    service_gid=65534
fi

# What "root:root" becomes in an installer. Without root it is the same account as
# the service, so a check that has to tell them apart uses a token instead.
root_owner="$runner_uid:$runner_gid"
root_token=held-by-root:held-by-root
# What "serviceradar:serviceradar" and "root:serviceradar" become, with tokens that
# tell them apart in the recorded chown calls.
service_owner="$service_uid:$service_gid"
rootgroup_owner="$runner_uid:$service_gid"
service_token=held-by-service:held-by-service
rootgroup_token=held-by-root:held-by-service

fail() {
    echo "$1" >&2
    cat "$test_root/install.log" >&2
    if [[ -e "$test_root/landed.log" ]]; then
        cat "$test_root/landed.log" >&2
    fi
    exit 1
}

# Prints the file that changing OPERAND reaches: the directory the command is in
# for ".", the link itself when NOFOLLOW is set, and otherwise what it resolves to.
landing_target() {
    if [[ "$1" == . ]]; then
        env pwd -P
    elif [[ -n "$2" && -L "$1" ]]; then
        printf '%s/%s\n' "$(cd -P "$(dirname "$1")" && pwd)" "$(basename "$1")"
    else
        readlink -f -- "$1"
    fi
}

# note_landing NAME ARGUMENT...
# Before a chown or chmod runs, notes each operand that reaches the outside
# directory or reaches another file than the one it names.
note_landing() {
    local name="$1" arg nofollow="" skipped="" target
    shift
    for arg; do
        [[ "$arg" != -*h* ]] || nofollow=1
    done
    for arg; do
        [[ "$arg" != -* ]] || continue
        if [[ -z "$skipped" ]]; then
            skipped=1
            continue
        fi
        target="$(landing_target "$arg" "$nofollow")"
        if [[ "$target" == "$test_root/outside" || "$target" == "$test_root/outside/"* ]] ||
            [[ "$arg" == /* && -n "$target" && "$target" != "${arg%/}" ]]; then
            echo "$name $arg -> $target" >> "$test_root/landed.log"
        fi
    done
}

# Puts a stand-in for chown or chmod in the scratch root that notes where each
# change lands before it makes it.
write_landing_guard() {
    {
        echo '#!/usr/bin/env bash'
        printf 'test_root=%q\n' "$test_root"
        declare -f landing_target note_landing
        printf 'note_landing %q "$@"\nexec %q "$@"\n' "$1" "$(command -v "$1")"
    } > "$test_root/bin/$1"
    chmod +x "$test_root/bin/$1"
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
        "$test_root/usr/local/bin" "$test_root/usr/local/lib/serviceradar/bin" \
        "$test_root/outside"
    for command in getent useradd groupadd usermod systemctl setcap restorecon; do
        printf '#!/bin/sh\nexit 0\n' > "$test_root/bin/$command"
    done
    printf '#!/bin/sh\necho Disabled\n' > "$test_root/bin/getenforce"
    chmod +x "$test_root/bin"/*
    write_landing_guard chown
    write_landing_guard chmod
    touch "$test_root/usr/bin/nats-server"
    for name in flow-collector log-collector profiler trapd; do
        touch "$test_root/usr/local/bin/serviceradar-$name"
    done
    for name in bumblebee-scan addon-example; do
        printf '#!/bin/sh\nexit 0\n' > "$test_root/usr/local/lib/serviceradar/bin/serviceradar-$name"
        chmod 0700 "$test_root/usr/local/lib/serviceradar/bin/serviceradar-$name"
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
        -e "s#/usr/local/#$test_root/usr/local/#g" \
        -e "s#/usr/bin/nats-server#$test_root/usr/bin/nats-server#g" \
        -e "s#/usr/bin/install#install#g" \
        -e "s#-o serviceradar -g serviceradar#-o ${service_owner%%:*} -g ${service_owner#*:}#g" \
        -e "s#serviceradar:serviceradar#$service_owner#g" \
        -e "s#nats:nats#$service_uid:$service_gid#g" \
        -e "s#root:serviceradar#$rootgroup_owner#g" \
        -e "s#root:root#$root_owner#g" \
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

outside_unchanged() {
    [[ ! -e "$test_root/landed.log" ]] &&
        [[ "$(describe "$test_root/outside")" == "$runner_uid:$runner_gid:700" ]] &&
        [[ "$(describe "$test_root/outside/sentinel")" == "$runner_uid:$runner_gid:600" ]] &&
        [[ "$(ls -A "$test_root/outside")" == sentinel ]] &&
        [[ "$(cat "$test_root/outside/sentinel")" == protected ]]
}

# check_installer INSTALLER OWNER:PATH:MODE...
# OWNER is "service" for the service account, "root" for root with its group, or
# "unchanged" when the installer only sets the mode. After a refusal the shared
# parent must have been given back with exactly the owner and mode it had, unless
# parent_open=1 says the installer never takes it. /run/serviceradar is not given
# back: the netprobe setup makes it the service account's with mode 750.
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
        if [[ "$path" == "$test_root"/run/serviceradar/* ]]; then
            check_runtime_parent "$installer"
        fi
    done
    for parent in etc/serviceradar var/lib/serviceradar; do
        [[ "$(describe "$test_root/$parent")" == "$service_uid:$service_gid:755" ]] ||
            fail "$installer changed the shared directory /$parent"
    done

    for spec in "$@"; do
        rest="${spec#*:}"
        path="$test_root${rest%:*}"
        prepare_recorded_root
        target="$test_root/outside"
        if [[ -f "$path" ]]; then
            target="$test_root/outside/sentinel"
        fi
        rm -rf "$path"
        mkdir -p "$(dirname "$path")"
        ln -s "$target" "$path"
        case "$path" in
            "$test_root"/etc/serviceradar/*) parent="$test_root/etc/serviceradar" ;;
            "$test_root"/var/lib/serviceradar/*) parent="$test_root/var/lib/serviceradar" ;;
            "$test_root"/run/serviceradar/*) parent="$test_root/run/serviceradar" ;;
            *) fail "$path is not below a shared directory" ;;
        esac
        parent_before="$(describe "$parent")"
        if root_owner="$root_token" service_owner="$service_token" \
            rootgroup_owner="$rootgroup_token" run_installer "$installer"; then
            fail "$installer accepted a symlink at $path"
        fi
        outside_unchanged || fail "$installer changed the target of the symlink at $path"
        grep -q 'refusing symlinked' "$test_root/install.log" ||
            fail "$installer failed at $path for another reason"
        if [[ "$parent" == "$test_root/run/serviceradar" ]]; then
            check_runtime_parent "$installer" recorded
            continue
        fi
        [[ "$parent_before" == "$service_uid:$service_gid:775" ]] ||
            fail "the refusal case for $path did not start from a group-writable $parent"
        if [[ "${parent_open:-}" == 1 ]]; then
            [[ -z "$(last_owner "$parent")" && "$(describe "$parent")" == "$parent_before" ]] ||
                fail "$installer changed $parent, which it leaves open"
        else
            check_parent_restored "$installer" "$parent"
        fi
    done
}

# check_runtime_parent INSTALLER [recorded]
# The netprobe setup creates /run/serviceradar for the service account with mode
# 750. In a recorded run the owner it names must be the service account's token.
check_runtime_parent() {
    local parent="$test_root/run/serviceradar"
    [[ ! -L "$parent" && "$(describe "$parent")" == "$service_uid:$service_gid:750" ]] ||
        fail "$1 left $parent as $(describe "$parent"), want $service_uid:$service_gid:750"
    if [[ "${2:-}" == recorded ]]; then
        [[ "$(last_owner "$parent")" == "$service_token" ]] ||
            fail "$1 gave $parent to '$(last_owner "$parent")', want $service_token"
    fi
}

# A held parent starts as the service account's with mode 775. stat reports that
# owner as numbers, which neither a token nor a fixed account name equals, so a
# restoration that names an account instead of the saved owner fails here.
check_parent_restored() {
    local installer="$1" parent="$2" owner
    owner="$(last_owner "$parent")"
    [[ "$owner" == "$service_uid:$service_gid" ]] ||
        fail "$installer gave $parent back to '${owner:-nobody}', want the saved $service_uid:$service_gid"
    [[ "$(describe "$parent")" == "$service_uid:$service_gid:775" ]] ||
        fail "$installer left $parent as $(describe "$parent"), want the saved mode 775"
}

# Prints the owner that the last recorded chown gave a path.
last_owner() {
    awk -v path="$1" '
        $2 == path || ($3 == "recursive" && index(path, $2 "/") == 1) { owner = $1 }
        END { print owner }
    ' "$test_root/owners.log"
}

# path_command NAME REAL ARGUMENT...
# Stands in for a command that changes paths, then runs it. Notes each change
# below a shared directory while the directory that holds the path was not first
# given to root and closed to others, and the owner that each chown names.
path_command() {
    local name="$1" real="$2" arg path shared dir recursive="" nofollow="" owner="" next=""
    local -a args=()
    shift 2
    echo "$name $*" >> "$test_root/commands.log"
    case "$name" in
        chown | chmod) note_landing "$name" "$@" ;;
    esac
    [[ "$name" != find ]] || recursive=recursive
    for arg; do
        if [[ "$arg" == /* && "$arg" != "$test_root"/* ]]; then
            echo "$name $arg" >> "$test_root/outside.log"
        fi
    done
    for arg; do
        [[ "$arg" != -*R* ]] || recursive=recursive
        [[ "$arg" != -*h* ]] || nofollow=1
    done
    for arg; do
        path="$arg"
        [[ "$arg" != . ]] || path="$PWD"
        for shared in "$test_root/etc/serviceradar" "$test_root/var/lib/serviceradar"; do
            if [[ "$path" == "$shared"/* ]]; then
                dir="$(dirname "$path")"
            elif [[ "$path" == "$shared" && -n "$recursive" ]]; then
                dir="$path"
            else
                continue
            fi
            if [[ "$(last_owner "$dir")" != "$root_token" ]] ||
                (( 0$(stat -c '%a' "$dir") & 022 )); then
                echo "$name $arg" >> "$test_root/unheld.log"
            fi
        done
    done
    for arg; do
        if [[ "$name" == chown && "$arg" != -* ]]; then
            if [[ -z "$owner" ]]; then
                owner="$arg"
                case "$owner" in
                    "$root_token") arg="$root_real" ;;
                    "$service_token") arg="$service_real" ;;
                    "$rootgroup_token") arg="$rootgroup_real" ;;
                esac
                [[ -n "$nofollow" ]] || owner="follows-links:$owner"
            elif [[ "$arg" == . ]]; then
                echo "${owner#follows-links:} $PWD $recursive" >> "$test_root/owners.log"
            else
                echo "$owner $arg $recursive" >> "$test_root/owners.log"
            fi
        fi
        args+=("$arg")
    done
    if [[ "$name" == install ]]; then
        for arg; do
            case "$next" in
                -o) owner="$arg" ;;
                -g) owner="$owner:$arg" ;;
            esac
            next="$arg"
        done
        if [[ -n "$owner" ]]; then
            echo "$owner ${!#} " >> "$test_root/owners.log"
            case "$owner" in
                "$root_token") owner="$root_real" ;;
                "$service_token") owner="$service_real" ;;
                "$rootgroup_token") owner="$rootgroup_real" ;;
            esac
            args=()
            next=""
            for arg; do
                case "$next" in
                    -o) arg="${owner%%:*}" ;;
                    -g) arg="${owner#*:}" ;;
                esac
                next="$arg"
                args+=("$arg")
            done
        fi
    fi
    if [[ "$name" == "${fail_command:-}" && "${!#}" == "${fail_operand:-}" ]]; then
        exit 1
    fi
    exec "$real" "${args[@]}"
}

# Prepares a root with group-writable shared directories and the stand-ins.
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
                root_real "$root_owner" service_real "$service_owner" \
                rootgroup_real "$rootgroup_owner"
            declare -f last_owner landing_target note_landing path_command
            printf 'path_command %q %q "$@"\n' "$command" "$(command -v "$command")"
        } > "$test_root/bin/$command"
    done
    chmod +x "$test_root/bin"/*
}

# While the service account can write to a directory it can replace the entries in
# it, so an installer may only change paths below a shared directory while root
# holds the directory they are in. It must then give the shared directories back.
# check_shared_dirs_held INSTALLER ETC VAR_LIB, each one of:
#   saved        given back with exactly the owner and mode it had (775)
#   service:MODE given to serviceradar:serviceradar with MODE
#   untouched    its owner never changed
check_shared_dirs_held() {
    local installer="$1" shared expect owner mode
    prepare_recorded_root
    root_owner="$root_token" service_owner="$service_token" rootgroup_owner="$rootgroup_token" \
        run_installer "$installer" ||
        fail "$installer failed with group-writable shared directories"
    if [[ -e "$test_root/unheld.log" ]]; then
        cat "$test_root/unheld.log" >&2
        fail "$installer changed paths the service account could replace"
    fi
    if [[ -e "$test_root/outside.log" ]]; then
        cat "$test_root/outside.log" >&2
        fail "$installer changed paths outside the scratch root"
    fi
    for shared in etc/serviceradar var/lib/serviceradar; do
        if [[ "$shared" == etc/serviceradar ]]; then expect="$2"; else expect="$3"; fi
        owner="$(last_owner "$test_root/$shared")" mode=775
        case "$expect" in
            saved)
                check_parent_restored "$installer" "$test_root/$shared"
                ;;
            service:*)
                mode="${expect#service:}"
                [[ "$owner" == "$service_token" ]] ||
                    fail "$installer gave /$shared to '$owner', want $service_token"
                ;;
            untouched)
                [[ -z "$owner" ]] || fail "$installer changed the owner of /$shared to $owner"
                ;;
        esac
        [[ "$(describe "$test_root/$shared")" == "$service_uid:$service_gid:$mode" ]] ||
            fail "$installer left /$shared as $(describe "$test_root/$shared"), want mode $mode"
    done
}

# check_final_owners INSTALLER OWNER:PATH...
# The last recorded chown of each path names the owner the package gives it:
# service (serviceradar:serviceradar), root (root:root) or rootgroup
# (root:serviceradar); none means the package never changes its owner. A path below a shared directory must not be reached
# through a link.
check_final_owners() {
    local installer="$1" spec owner path want got
    shift
    prepare_recorded_root
    root_owner="$root_token" service_owner="$service_token" rootgroup_owner="$rootgroup_token" \
        run_installer "$installer" || fail "$installer failed with recorded owners"
    for spec; do
        owner="${spec%%:*}" path="$test_root${spec#*:}"
        case "$owner" in
            service) want="$service_token" ;;
            root) want="$root_token" ;;
            rootgroup) want="$rootgroup_token" ;;
            none) want="" ;;
        esac
        got="$(last_owner "$path")"
        case "$path" in
            "$test_root"/etc/serviceradar/* | "$test_root"/var/lib/serviceradar/* | \
                "$test_root"/run/serviceradar/*) ;;
            *) got="${got#follows-links:}" ;;
        esac
        [[ "$got" == "$want" ]] || fail "$installer left $path to ${got:-no owner}, want $want"
    done
}

# check_setgid_cleared INSTALLER PATH:MODE...
# A directory that had the setgid bit ends with exactly the mode the package sets.
check_setgid_cleared() {
    local installer="$1" spec path
    shift
    prepare_root
    for spec; do
        path="$test_root${spec%:*}"
        mkdir -p "$path"
        chmod 2775 "$path"
        [[ "$(stat -c '%a' "$path")" == 2775 ]] || fail "could not set the setgid bit on $path"
    done
    run_installer "$installer" || fail "$installer failed over setgid directories"
    for spec; do
        path="$test_root${spec%:*}"
        [[ "$(stat -c '%a' "$path")" == "${spec##*:}" ]] ||
            fail "$installer left $path as $(stat -c '%a' "$path"), want ${spec##*:}"
    done
}

# An installer that stops while it holds /etc/serviceradar gives it back.
check_given_back_when_stopped() {
    local installer="$1"
    prepare_recorded_root
    printf '#!/bin/sh\nexit 1\n' > "$test_root/bin/find"
    if root_owner="$root_token" service_owner="$service_token" \
        rootgroup_owner="$rootgroup_token" run_installer "$installer"; then
        fail "$installer ignored a failed command"
    fi
    check_parent_restored "$installer" "$test_root/etc/serviceradar"
}

# A directory below /etc/serviceradar that cannot be taken over stops the
# installer before anything below that directory changes.
check_directory_lock_failure() {
    local installer="$1" tree="$test_root/etc/serviceradar" failing
    for failing in chown chmod; do
        prepare_recorded_root
        if fail_command="$failing" fail_operand="$tree/certs" root_owner="$root_token" \
            service_owner="$service_token" rootgroup_owner="$rootgroup_token" \
            run_installer "$installer"; then
            fail "$installer went on after $failing failed on $tree/certs"
        fi
        grep -q -x -F "$failing -h $root_token $tree/certs" "$test_root/commands.log" ||
            grep -q -x -F "$failing 755 $tree/certs" "$test_root/commands.log" ||
            fail "$installer never tried $failing on $tree/certs"
        if grep -F -e "$tree/certs/" -e " -R " "$test_root/commands.log" >&2; then
            fail "$installer changed entries below $tree/certs after $failing failed on it"
        fi
        check_parent_restored "$installer" "$tree"
    done
}

# These two packages give everything below /etc/serviceradar to the service
# account. Links there stay as they are, and so do their targets. Only regular
# files get the mode; a FIFO keeps its own.
check_config_tree() {
    local installer="$1" tree="$test_root/etc/serviceradar" path
    prepare_root
    touch "$tree/certs/entry.pem"
    mkfifo -m 0600 "$tree/certs/pipe"
    ln -s "$test_root/outside" "$tree/linked-directory"
    ln -s "$test_root/outside/sentinel" "$tree/certs/linked-file"
    run_installer "$installer" || fail "$installer failed with links below $tree"
    for path in "$tree" "$tree/trapd.json" "$tree/certs" "$tree/certs/entry.pem"; do
        [[ "$(describe "$path")" == "$service_uid:$service_gid:755" ]] ||
            fail "$installer left $path as $(describe "$path")"
    done
    [[ "$(describe "$tree/certs/pipe")" == "$service_uid:$service_gid:600" ]] ||
        fail "$installer left $tree/certs/pipe as $(describe "$tree/certs/pipe")"
    [[ "$(readlink "$tree/linked-directory")" == "$test_root/outside" &&
        "$(readlink "$tree/certs/linked-file")" == "$test_root/outside/sentinel" ]] ||
        fail "$installer changed a link below $tree"
    outside_unchanged || fail "$installer changed the target of a link below $tree"
}

# These leave the shared directory open and work on the directory they are
# in. Put a link at its path just before each change: the target must not change.
# Going on in the moved directory and refusing the link are both fine; shells differ
# in whether they notice the move.
check_replaced_directory() {
    local installer="$1" path="$test_root$2" command
    prepare_root
    mkdir -p "$path"
    for command in chown chmod; do
        {
            echo '#!/usr/bin/env bash'
            printf 'test_root=%q\n' "$test_root"
            declare -f landing_target note_landing
            cat <<EOF
if [[ . -ef "$path" || "\${!#}" == "$path"* ]] && [[ ! -L "$path" ]]; then
    mv "$path" "$test_root/moved"
    ln -s "$test_root/outside" "$path"
fi
note_landing $command "\$@"
exec "$(command -v "$command")" "\$@"
EOF
        } > "$test_root/bin/$command"
    done
    chmod +x "$test_root/bin"/*
    run_installer "$installer" || grep -q 'refusing symlinked' "$test_root/install.log" ||
        fail "$installer failed when $path was replaced"
    [[ -L "$path" ]] || fail "$installer never changed $path"
    outside_unchanged || fail "$installer followed the link that replaced $path"
}

# A link at PATH is refused whether it points to a directory, a file or nothing.
check_link_kinds() {
    local installer="$1" path="$test_root$2" target
    for target in "$test_root/outside" "$test_root/outside/sentinel" "$test_root/outside/missing"; do
        prepare_root
        rm -rf "$path"
        ln -s "$target" "$path"
        if run_installer "$installer"; then
            fail "$installer accepted a symlink at $path to $target"
        fi
        grep -q -F -x -e "Error: refusing symlinked $path" "$test_root/install.log" ||
            fail "$installer failed at $path to $target for another reason"
        outside_unchanged || fail "$installer changed the target of the symlink at $path"
    done
}

# check_linked_parent INSTALLER PARENT...
# A shared directory that is itself a link is refused before anything uses it.
check_linked_parent() {
    local installer="$1" parent
    shift
    for parent; do
        prepare_root
        rm -rf "${test_root:?}$parent"
        ln -s "$test_root/outside" "$test_root$parent"
        if run_installer "$installer"; then
            fail "$installer accepted a symlinked $parent"
        fi
        grep -q -F -x -e "Error: refusing symlinked $test_root$parent" \
            -e "refusing symlinked $test_root$parent" "$test_root/install.log" ||
            fail "$installer failed with a symlinked $parent for another reason"
        outside_unchanged || fail "$installer followed the symlinked $parent"
    done
}

# The add-on binary is prepared in the scratch root, not on the host.
check_addon_binary() {
    local installer="$1" binary="$test_root/usr/local/lib/serviceradar/bin/$2"
    prepare_root
    run_installer "$installer" || fail "$installer failed on a clean host"
    [[ "$(describe "$binary")" == "$runner_uid:$runner_gid:755" ]] ||
        fail "$installer left $binary as $(describe "$binary")"
}

bumblebee=/var/lib/serviceradar/bumblebee
check_installer "$bumblebee_postinstall" \
    "root:$bumblebee:770" "root:$bumblebee/cache:770" "root:$bumblebee/catalog:770" \
    "root:$bumblebee/profile:770" "root:$bumblebee/spool:750" \
    "root:$bumblebee/spool/runs:750" "root:$bumblebee/tmp:770" \
    root:/etc/serviceradar/bumblebee-scan.json:640
check_shared_dirs_held "$bumblebee_postinstall" saved saved
check_linked_parent "$bumblebee_postinstall" /var/lib/serviceradar /etc/serviceradar
check_addon_binary "$bumblebee_postinstall" serviceradar-bumblebee-scan
check_final_owners "$bumblebee_postinstall" \
    "rootgroup:$bumblebee" "rootgroup:$bumblebee/cache" "rootgroup:$bumblebee/catalog" \
    "rootgroup:$bumblebee/profile" "rootgroup:$bumblebee/spool" \
    "rootgroup:$bumblebee/spool/runs" "rootgroup:$bumblebee/tmp" \
    rootgroup:/etc/serviceradar/bumblebee-scan.json \
    root:/usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan
check_setgid_cleared "$bumblebee_postinstall" "$bumblebee:770" "$bumblebee/spool:750"

check_installer "$template_postinstall" \
    root:/var/lib/serviceradar/example-addon:750 \
    root:/var/lib/serviceradar/example-addon/spool:750 \
    root:/etc/serviceradar/serviceradar-addon-example.json:640
check_shared_dirs_held "$template_postinstall" saved saved
check_linked_parent "$template_postinstall" /var/lib/serviceradar /etc/serviceradar
check_addon_binary "$template_postinstall" serviceradar-addon-example
check_final_owners "$template_postinstall" \
    rootgroup:/var/lib/serviceradar/example-addon \
    rootgroup:/var/lib/serviceradar/example-addon/spool \
    rootgroup:/etc/serviceradar/serviceradar-addon-example.json \
    root:/usr/local/lib/serviceradar/bin/serviceradar-addon-example
check_setgid_cleared "$template_postinstall" /var/lib/serviceradar/example-addon:750 \
    /var/lib/serviceradar/example-addon/spool:750

check_installer "$faker_postinstall" service:/var/lib/serviceradar/faker:755
check_shared_dirs_held "$faker_postinstall" untouched saved
check_linked_parent "$faker_postinstall" /var/lib/serviceradar /etc/serviceradar
check_final_owners "$faker_postinstall" service:/var/lib/serviceradar/faker \
    service:/var/log/serviceradar

check_installer "$flow_postinstall" service:/etc/serviceradar/flow-collector.json:644
check_shared_dirs_held "$flow_postinstall" saved service:775
check_linked_parent "$flow_postinstall" /var/lib/serviceradar /etc/serviceradar
check_final_owners "$flow_postinstall" service:/var/log/serviceradar \
    service:/var/lib/serviceradar service:/usr/local/bin/serviceradar-flow-collector \
    service:/etc/serviceradar/flow-collector.json

check_installer "$log_postinstall" service:/etc/serviceradar/log-collector.toml:644
check_shared_dirs_held "$log_postinstall" saved untouched
check_linked_parent "$log_postinstall" /etc/serviceradar
check_final_owners "$log_postinstall" service:/var/log/serviceradar \
    service:/usr/local/bin/serviceradar-log-collector \
    service:/etc/serviceradar/log-collector.toml

check_installer "$profiler_postinstall" service:/etc/serviceradar/profiler.toml:644
check_shared_dirs_held "$profiler_postinstall" saved untouched
check_linked_parent "$profiler_postinstall" /etc/serviceradar
check_final_owners "$profiler_postinstall" service:/etc/serviceradar/profiler.toml

check_installer "$trapd_postinstall" service:/etc/serviceradar/trapd.json:644
check_shared_dirs_held "$trapd_postinstall" saved untouched
check_linked_parent "$trapd_postinstall" /etc/serviceradar
check_final_owners "$trapd_postinstall" service:/var/log/serviceradar \
    service:/usr/local/bin/serviceradar-trapd service:/etc/serviceradar/trapd.json

# The NATS scriptlet and the netprobe setup never take their shared parent; they
# work on the directory they are in, so the parent stays open on purpose.
parent_open=1 check_installer "$nats_spec" unchanged:/etc/serviceradar/certs:750
check_link_kinds "$nats_spec" /etc/serviceradar/certs
check_linked_parent "$nats_spec" /etc/serviceradar
check_replaced_directory "$nats_spec" /etc/serviceradar/certs
check_final_owners "$nats_spec" none:/etc/serviceradar/certs

parent_open=1 check_installer "$netprobe_unit" \
    service:/run/serviceradar/netprobe:750 service:/var/lib/serviceradar/netprobe:750
for dir in /run/serviceradar/netprobe /var/lib/serviceradar/netprobe; do
    check_replaced_directory "$netprobe_unit" "$dir"
done
check_linked_parent "$netprobe_unit" /var/lib/serviceradar
check_final_owners "$netprobe_unit" service:/run/serviceradar/netprobe \
    service:/var/lib/serviceradar/netprobe
check_setgid_cleared "$netprobe_unit" /run/serviceradar/netprobe:750 \
    /var/lib/serviceradar/netprobe:750

check_config_tree "$datasvc_postinstall"
check_shared_dirs_held "$datasvc_postinstall" service:755 untouched
check_given_back_when_stopped "$datasvc_postinstall"
check_directory_lock_failure "$datasvc_postinstall"
check_linked_parent "$datasvc_postinstall" /var/lib/serviceradar /etc/serviceradar
check_final_owners "$datasvc_postinstall" service:/etc/serviceradar \
    service:/etc/serviceradar/trapd.json service:/etc/serviceradar/certs \
    service:/etc/serviceradar/certs/entry.pem

check_config_tree "$sync_postinstall"
component_dir=dusk check_shared_dirs_held "$sync_postinstall" service:755 untouched
check_given_back_when_stopped "$sync_postinstall"
check_directory_lock_failure "$sync_postinstall"
check_linked_parent "$sync_postinstall" /var/lib/serviceradar /etc/serviceradar
component_dir=dusk check_final_owners "$sync_postinstall" service:/etc/serviceradar \
    service:/etc/serviceradar/trapd.json service:/etc/serviceradar/certs \
    service:/etc/serviceradar/certs/entry.pem service:/etc/serviceradar/checkers
