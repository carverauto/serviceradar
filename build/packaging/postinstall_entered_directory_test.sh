#!/usr/bin/env bash
# Runs the two NATS post-install scripts and the directory setup of the netprobe unit
# in a scratch root. They prepare directories in trees that the service account or the
# nats account owns.
set -euo pipefail

nats_spec="$1"
nats_postinstall="$2"
netprobe_unit="$3"
# shellcheck source=build/packaging/postinstall_test_helpers.sh
source "$4"
# shellcheck source=build/packaging/postinstall_installer_harness.sh
source "$5"

# An installer works on the directory it is in. Put a link at its path just before each
# change: the target must not change. Going on in the moved directory and refusing the
# link are both fine; shells differ in whether they notice the move.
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
        mkdir -p "$(dirname "$path")"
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

# The trees of an earlier version, with a server that runs: others cannot search the
# directories, which hand their group to new entries, and one log file does not exist.
nats_upgrade_tree() {
    local dir
    make_open_dirs /var/lib/nats /var/lib/nats/jetstream /var/log/nats
    for dir in "$test_root/var/lib/nats" "$test_root/var/log/nats"; do
        chmod 2770 "$dir"
        [[ "$(stat -c '%a' "$dir")" == 2770 ]] || fail "could not set the setgid bit on $dir"
    done
    mkdir -m 0700 "$test_root/var/lib/nats/jetstream/stream"
    printf 'earlier line\n' > "$test_root/var/log/nats/nats.log"
    chmod 0666 "$test_root/var/log/nats/nats.log"
}

# Prints each path that the NATS packages prepare with its recorded owner, its mode
# and its kind.
nats_paths() {
    local path kind
    for path in lib/nats lib/nats/jetstream log/nats log/nats/nats.log log/nats/nats-error.log; do
        if [[ -L "$test_root/var/$path" ]]; then kind=link
        elif [[ -d "$test_root/var/$path" ]]; then kind=directory
        elif [[ -f "$test_root/var/$path" ]]; then kind=file
        else kind=other
        fi
        echo "$path $(last_owner "$test_root/var/$path") $(stat -c '%a' "$test_root/var/$path") $kind"
    done
}

# prepared_nats_paths OWNER LOGMODE
# Prints what nats_paths must say when everything is prepared.
prepared_nats_paths() {
    printf '%s\n' "lib/nats $1 750 directory" "lib/nats/jetstream $1 750 directory" \
        "log/nats $1 750 directory" "log/nats/nats.log $1 $2 file" \
        "log/nats/nats-error.log $1 $2 file"
}

# check_nats_upgrade INSTALLER OWNER LOGMODE
check_nats_upgrade() {
    local dir owner mode want store="$test_root/var/lib/nats" logs="$test_root/var/log/nats"
    held_roots="var/lib/nats var/log/nats" prepare_tree=nats_upgrade_tree \
        watched_dirs="$store $logs" check_held "$1"
    [[ "$(nats_paths)" == "$(prepared_nats_paths "$2" "$3")" ]] ||
        fail "$1 ended with:"$'\n'"$(nats_paths)"
    [[ "$(cat "$test_root/var/log/nats/nats.log")" == 'earlier line' ]] ||
        fail "$1 changed the content of nats.log"
    [[ "$(stat -c '%a' "$store/jetstream/stream")" == 700 ]] ||
        fail "$1 changed the mode of a directory that the server made"
    # Root holds the store with its own group and mode 711, so a server that runs
    # meanwhile can only search it as one of the others, and the logs with mode 750.
    # The setgid bit they had is gone while root holds them.
    for dir in "$store" "$logs"; do
        grep -q -F "$dir $root_token " "$test_root/watched.log" || fail "$1 never held $dir"
    done
    while read -r dir owner mode; do
        want=750
        [[ "$dir" != "$store" ]] || want=711
        [[ "$owner" != "$root_token" || "$mode" == "$want" ]] ||
            fail "$1 held $dir with mode $mode, want $want"
    done < "$test_root/watched.log"
}

# check_nats_log_not_file INSTALLER
# A log entry that is not a regular file is refused before its owner or mode changes.
check_nats_log_not_file() {
    local log kind path before
    for log in nats.log nats-error.log; do
        for kind in directory fifo; do
            prepare_tree=nats_upgrade_tree prepare_recorded_root
            path="$test_root/var/log/nats/$log"
            rm -f "$path"
            if [[ "$kind" == directory ]]; then mkdir -m 0700 "$path"; else mkfifo -m 0600 "$path"; fi
            before="$(describe "$path") $(stat -c '%F' "$path")"
            if run_recorded "$1"; then
                fail "$1 accepted a $kind at $path"
            fi
            grep -q -F -x "Error: refusing $path, which is not a regular file" \
                "$test_root/install.log" || fail "$1 failed at a $kind at $path for another reason"
            [[ -z "$(last_owner "$path")" ]] ||
                fail "$1 gave the $kind at $path to $(last_owner "$path")"
            [[ "$(describe "$path") $(stat -c '%F' "$path")" == "$before" ]] ||
                fail "$1 changed the $kind at $path from $before to $(describe "$path")"
        done
    done
}

# check_nats_file_vanishes INSTALLER OWNER LOGMODE
# A server that runs can remove a file while chown walks its tree, and chown then
# fails. Here it fails before it changes anything. The installer goes on, and what the
# package prepares has its owner and mode all the same.
check_nats_file_vanishes() {
    prepare_tree=nats_upgrade_tree prepare_recorded_root
    mv "$test_root/bin/chown" "$test_root/bin/recorded-chown"
    cat > "$test_root/bin/chown" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" -R "* ]]; then
    touch "$test_root/vanished"
    echo "chown: cannot access 'example.blk': No such file or directory" >&2
    exit 1
fi
exec "$test_root/bin/recorded-chown" "\$@"
EOF
    chmod +x "$test_root/bin/chown"
    run_recorded "$1" 2 || fail "$1 failed because a file of the server vanished"
    [[ -e "$test_root/vanished" ]] || fail "$1 never changed the owner of the server's files"
    [[ "$(nats_paths)" == "$(prepared_nats_paths "$2" "$3")" ]] ||
        fail "$1 ended without the server's files with:"$'\n'"$(nats_paths)"
}

# check_nats_owner_failure INSTALLER
# The server cannot use its store or its logs without their owner, so a failure to set
# that does stop the installer.
check_nats_owner_failure() {
    local path
    for path in /var/lib/nats/jetstream /var/log/nats/nats.log; do
        prepare_tree=nats_upgrade_tree prepare_recorded_root
        if fail_command=chown fail_operand="$test_root$path" run_recorded "$1"; then
            fail "$1 went on after chown failed on $path"
        fi
    done
}

# check_nats_handoff_retried INSTALLER OWNER
# When the store cannot be given to nats once, the installer fails, and on its way
# out it still gives both directories to nats with mode 750.
check_nats_handoff_retried() {
    prepare_tree=nats_upgrade_tree prepare_recorded_root
    if fail_command=chmod fail_operand="$test_root/var/lib/nats" fail_argument=750 fail_once=1 \
        run_recorded "$1"; then
        fail "$1 went on after it could not give /var/lib/nats to nats"
    fi
    [[ -e "$test_root/failed-once" ]] || fail "$1 never gave /var/lib/nats to nats"
    [[ "$(nats_paths 2> /dev/null | grep -E '^l[a-z]+/nats ')" == \
        "lib/nats $2 750 directory"$'\n'"log/nats $2 750 directory" ]] ||
        fail "$1 did not give its directories back:"$'\n'"$(nats_paths 2>&1)"
}

# check_nats_given_back_on_term INSTALLER OWNER
check_nats_given_back_on_term() {
    local run_shell
    for run_shell in "${sh_shells[@]}"; do
        held_roots="var/lib/nats var/log/nats" prepare_tree=nats_upgrade_tree \
            run_until_term "$1" chmod /var/log/nats/nats.log
        [[ "$(nats_paths 2> /dev/null | grep -E '^l[a-z]+/nats ')" == \
            "lib/nats $2 750 directory"$'\n'"log/nats $2 750 directory" ]] ||
            fail "$1 did not give its directories back:"$'\n'"$(nats_paths 2>&1)"
    done
}

for installer in "$nats_spec" "$nats_postinstall"; do
    owner="$nats_token" log_mode=750
    if [[ "$installer" == "$nats_postinstall" ]]; then
        owner="$natsgroup_token" log_mode=640
    fi
    check_nats_upgrade "$installer" "$owner" "$log_mode"
    check_nats_file_vanishes "$installer" "$owner" "$log_mode"
    check_nats_owner_failure "$installer"
    check_nats_log_not_file "$installer"
    check_nats_given_back_on_term "$installer" "$owner"
    check_nats_handoff_retried "$installer" "$owner"
    check_linked_parent "$installer" /var/lib/nats /var/log/nats /etc/serviceradar
    for path in /var/lib/nats/jetstream /var/log/nats/nats.log /var/log/nats/nats-error.log; do
        check_link_kinds "$installer" "$path"
    done
    check_replaced_directory "$installer" /var/lib/nats/jetstream
    check_exchanged_while_entered "$installer" /var/lib/nats/jetstream
    check_exchanged_while_entered "$installer" /var/log/nats
    check_linked_var_lib "$installer" /var/lib/nats:750 /var/lib/nats/jetstream:750
done

# The scriptlet starts or restarts the service only after everything is prepared.
for transaction in 1 2; do
    prepare_recorded_root
    nats_upgrade_tree
    {
        echo '#!/usr/bin/env bash'
        printf 'test_root=%q\n' "$test_root"
        declare -f last_owner nats_paths
        echo '[[ -e "$test_root/at-start" ]] || nats_paths > "$test_root/at-start"'
    } > "$test_root/bin/systemctl"
    run_recorded "$nats_spec" "$transaction" || fail "$nats_spec failed with a recorded start"
    [[ "$(cat "$test_root/at-start")" == "$(prepared_nats_paths "$nats_token" 750)" ]] ||
        fail "transaction $transaction started with:"$'\n'"$(cat "$test_root/at-start")"
done

# The scriptlet and the netprobe setup never take these shared parents; they work on
# the directory they are in, so the parent stays open on purpose.
certs=/etc/serviceradar/certs
parent_open=1 check_installer "$nats_spec" "unchanged:$certs:750"
check_link_kinds "$nats_spec" "$certs"
check_replaced_directory "$nats_spec" "$certs"
check_exchanged_while_entered "$nats_spec" "$certs"
check_final_owners "$nats_spec" "none:$certs"

# systemd runs the netprobe setup with /bin/sh, which is bash on some distributions.
# The pwd builtin of bash answers from the path it was given, so the setup must ask
# /bin/pwd under each shell.
for run_shell in "${sh_shells[@]}"; do
    echo "netprobe setup under $(shell_name "$run_shell")"
    parent_open=1 check_installer "$netprobe_unit" \
        service:/run/serviceradar/netprobe:750 service:/var/lib/serviceradar/netprobe:750
    for dir in /run/serviceradar/netprobe /var/lib/serviceradar/netprobe; do
        check_replaced_directory "$netprobe_unit" "$dir"
    done
    check_linked_parent "$netprobe_unit" /var/lib/serviceradar
    check_linked_var_lib "$netprobe_unit" /var/lib/serviceradar/netprobe:750
    check_final_owners "$netprobe_unit" service:/run/serviceradar/netprobe \
        service:/var/lib/serviceradar/netprobe
    check_setgid_cleared "$netprobe_unit" /run/serviceradar/netprobe:750 \
        /var/lib/serviceradar/netprobe:750
done
unset run_shell
for dir in /run/serviceradar/netprobe /var/lib/serviceradar/netprobe; do
    check_exchanged_while_entered "$netprobe_unit" "$dir"
done
