#!/usr/bin/env bash
# Sourced by postinstall_installer_harness.sh after fixture setup.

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
