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
        if run_recorded "$installer"; then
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

# check_held INSTALLER
# While an account can write to a directory it can replace the entries in it, so an
# installer may only change paths below held_roots while root holds the directory they
# are in. Even then a unit start can undo the hold, so the owner and mode of a
# directory are set from inside it. tree_walk=1 allows find to do that by path.
check_held() {
    local log
    prepare_recorded_root
    run_recorded "$1" || fail "$1 failed with group-writable shared directories"
    [[ -z "${tree_walk:-}" ]] || rm -f "$test_root/bypath.log"
    for log in unheld outside bypath; do
        if [[ -e "$test_root/$log.log" ]]; then
            cat "$test_root/$log.log" >&2
            fail "$1 made the changes above ($log)"
        fi
    done
}

# check_shared_dirs_held INSTALLER ETC VAR_LIB, each one of:
#   saved        given back with exactly the owner and mode it had (775)
#   service:MODE given to serviceradar:serviceradar with MODE
#   root:MODE    kept by root with MODE
#   untouched    its owner never changed
check_shared_dirs_held() {
    local installer="$1" shared expect owner mode want
    check_held "$installer"
    for shared in etc/serviceradar var/lib/serviceradar; do
        if [[ "$shared" == etc/serviceradar ]]; then expect="$2"; else expect="$3"; fi
        owner="$(last_owner "$test_root/$shared")" mode=775 want="$service_uid:$service_gid"
        case "$expect" in
            saved)
                check_parent_restored "$installer" "$test_root/$shared"
                ;;
            service:* | root:*)
                mode="${expect#*:}"
                [[ "$expect" != service:* || "$owner" == "$service_token" ]] ||
                    fail "$installer gave /$shared to '$owner', want $service_token"
                if [[ "$expect" == root:* ]]; then
                    want="$runner_uid:$runner_gid"
                    [[ "$owner" == "$root_token" ]] ||
                        fail "$installer gave /$shared to '$owner', want $root_token"
                fi
                ;;
            untouched)
                [[ -z "$owner" ]] || fail "$installer changed the owner of /$shared to $owner"
                ;;
        esac
        [[ "$(describe "$test_root/$shared")" == "$want:$mode" ]] ||
            fail "$installer left /$shared as $(describe "$test_root/$shared"), want $want:$mode"
    done
}

# check_final_owners INSTALLER OWNER:PATH...
# The last recorded chown of each path names the owner the package gives it:
# service (serviceradar:serviceradar), root (root:root) or rootgroup
# (root:serviceradar); none means the package never changes its owner. A path below a shared directory must not be
# reached through a link.
check_final_owners() {
    local installer="$1" spec owner path want got
    shift
    prepare_recorded_root
    run_recorded "$installer" || fail "$installer failed with recorded owners"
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

# check_exchanged_while_entered INSTALLER PATH
# The entry at PATH is exchanged for a link after the shell entered the directory and
# just before /bin/pwd answers. The installer must see that it is not in the directory
# at PATH any more and stop, with neither that directory nor the target of the link
# changed, and with no chown or chmod recorded for that directory, which holds also
# when the service account is the runner's own. tree_walk=1 allows a recursive chown
# by path to change the owner. This
# exercises the comparison with the answer of the program, in each shell. It does not
# reproduce how the builtin of bash answers: an installer that asks the builtin never
# calls the stand-in, and fails here for that.
check_exchanged_while_entered() {
    local installer="$1" path="$test_root$2" run_shell before format='%u:%g:%a'
    [[ -z "${tree_walk:-}" ]] || format='%a'
    for run_shell in "${sh_shells[@]}"; do
        prepare_root
        mkdir -p "$path"
        write_entered_pwd "$path"
        before="$(stat -c "$format" "$path")"
        if run_installer "$installer"; then
            fail "$installer went on after $path was exchanged"
        fi
        [[ -L "$path" ]] || fail "$installer never asked /bin/pwd inside $path"
        [[ "$(stat -c "$format" "$test_root/moved")" == "$before" ]] ||
            fail "$installer changed $path to $(describe "$test_root/moved") before it knew where it was"
        if [[ -e "$test_root/changes.log" ]] &&
            awk -v entered="$path" -v moved="$test_root/moved" -v walk="${tree_walk:-}" '
                ($2 == entered || $2 == moved) && !(walk != "" && $3 == "recursive") { found = 1 }
                END { exit !found }
            ' "$test_root/changes.log"; then
            cat "$test_root/changes.log" >&2
            fail "$installer ran the changes above on $path before it knew where it was"
        fi
        grep -q -F "refusing symlinked $path" "$test_root/install.log" ||
            fail "$installer failed for another reason after $path was exchanged"
        outside_unchanged || fail "$installer followed the link that replaced $path"
        echo "exchanged while entered: $2 ($(basename "$installer"), $(shell_name "$run_shell"))"
    done
}

# check_exchanged_after_lock INSTALLER LOCKED MODE PATH
# A unit start can give a directory back to its owner while the installer works below
# it, and an entry in it can then be exchanged. Exchange PATH for a link right after
# chmod gave LOCKED its MODE. Nothing may be created, removed or changed in the target.
check_exchanged_after_lock() {
    local installer="$1" path="$test_root$4"
    prepare_recorded_root
    # The name of the file that the agent package removes.
    touch "$test_root/outside/serviceradar-agent.new"
    mv "$test_root/bin/chmod" "$test_root/bin/recorded-chmod"
    cat > "$test_root/bin/chmod" <<EOF
#!/usr/bin/env bash
"$test_root/bin/recorded-chmod" "\$@" || exit
if [[ "\$1" == "$3" && "\$PWD" == "$test_root$2" && ! -L "$path" ]]; then
    mv "$path" "$test_root/moved"
    ln -s "$test_root/outside" "$path"
fi
EOF
    chmod +x "$test_root/bin/chmod"
    if run_recorded "$installer"; then
        fail "$installer went on after $path was exchanged"
    fi
    [[ -L "$path" ]] || fail "$path was never exchanged"
    rm "$test_root/outside/serviceradar-agent.new" ||
        fail "$installer removed a file through the link that replaced $path"
    outside_unchanged || fail "$installer followed the link that replaced $path"
}

# check_linked_var_lib INSTALLER PATH:MODE...
# An administrator can have moved /var/lib and left a link. The installer works there.
check_linked_var_lib() {
    local installer="$1" spec
    shift
    prepare_root
    mv "$test_root/var/lib" "$test_root/data"
    ln -s "$test_root/data" "$test_root/var/lib"
    run_installer "$installer" || fail "$installer failed with a linked /var/lib"
    for spec; do
        [[ "$(stat -c '%a' "$test_root${spec%:*}")" == "${spec##*:}" ]] ||
            fail "$installer left ${spec%:*} as $(stat -c '%a' "$test_root${spec%:*}"), want ${spec##*:}"
    done
}

# run_until_term INSTALLER COMMAND OPERAND
# Sends TERM to the installer from COMMAND when it is called for OPERAND.
run_until_term() {
    prepare_recorded_root
    if signal_command="$2" signal_operand="$test_root$3" run_recorded "$1"; then
        fail "$1 went on after TERM"
    fi
    [[ -e "$test_root/signalled" ]] || fail "$1 never called $2 for $3"
}
