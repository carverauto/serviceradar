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
# directories, and one log file does not exist.
nats_upgrade_tree() {
    make_open_dirs /var/lib/nats /var/lib/nats/jetstream /var/log/nats
    chmod 0770 "$test_root/var/lib/nats"
    mkdir -m 0700 "$test_root/var/lib/nats/jetstream/stream"
    printf 'earlier line\n' > "$test_root/var/log/nats/nats.log"
    chmod 0666 "$test_root/var/log/nats/nats.log"
}

# Prints each path that the NATS packages prepare with its recorded owner and mode.
nats_paths() {
    local path
    for path in lib/nats lib/nats/jetstream log/nats log/nats/nats.log log/nats/nats-error.log; do
        echo "$path $(last_owner "$test_root/var/$path") $(stat -c '%a' "$test_root/var/$path")"
    done
}

# prepared_nats_paths OWNER LOGMODE
# Prints what nats_paths must say when everything is prepared.
prepared_nats_paths() {
    printf '%s\n' "lib/nats $1 750" "lib/nats/jetstream $1 750" "log/nats $1 750" \
        "log/nats/nats.log $1 $2" "log/nats/nats-error.log $1 $2"
}

# check_nats_upgrade INSTALLER OWNER LOGMODE TRANSACTION
check_nats_upgrade() {
    local owner mode store="$test_root/var/lib/nats"
    held_roots="var/lib/nats var/log/nats" prepare_tree=nats_upgrade_tree watched_dir="$store" \
        check_held "$1" "$4"
    [[ "$(nats_paths)" == "$(prepared_nats_paths "$2" "$3")" ]] ||
        fail "$1 ended with:"$'\n'"$(nats_paths)"
    [[ "$(cat "$test_root/var/log/nats/nats.log")" == 'earlier line' ]] ||
        fail "$1 changed the content of nats.log"
    [[ "$(stat -c '%a' "$store/jetstream/stream")" == 700 ]] ||
        fail "$1 changed the mode of a directory that the server made"
    # Root holds the directory with its own group, so a server that runs meanwhile
    # can only search it as one of the others.
    grep -q -F "$root_token " "$test_root/watched.log" || fail "$1 never held $store"
    while read -r owner mode; do
        [[ "$owner" != "$root_token" ]] || (( 0$mode & 1 )) ||
            fail "$1 shut a running server out of $store (mode $mode)"
    done < "$test_root/watched.log"
}

# check_nats_given_back_on_term INSTALLER OWNER
check_nats_given_back_on_term() {
    local run_shell
    for run_shell in "${sh_shells[@]}"; do
        held_roots="var/lib/nats var/log/nats" prepare_tree=nats_upgrade_tree \
            run_until_term "$1" chmod /var/log/nats/nats.log
        [[ "$(nats_paths 2> /dev/null | grep -E '^l[a-z]+/nats ')" == \
            "lib/nats $2 750"$'\n'"log/nats $2 750" ]] ||
            fail "$1 did not give its directories back:"$'\n'"$(nats_paths 2>&1)"
    done
}

for installer in "$nats_spec" "$nats_postinstall"; do
    owner="$nats_token" log_mode=750
    if [[ "$installer" == "$nats_postinstall" ]]; then
        owner="$natsgroup_token" log_mode=640
    fi
    check_nats_upgrade "$installer" "$owner" "$log_mode" 1
    check_nats_upgrade "$installer" "$owner" "$log_mode" 2
    check_nats_given_back_on_term "$installer" "$owner"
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

parent_open=1 check_installer "$netprobe_unit" \
    service:/run/serviceradar/netprobe:750 service:/var/lib/serviceradar/netprobe:750
for dir in /run/serviceradar/netprobe /var/lib/serviceradar/netprobe; do
    check_replaced_directory "$netprobe_unit" "$dir"
    check_exchanged_while_entered "$netprobe_unit" "$dir"
done
check_linked_parent "$netprobe_unit" /var/lib/serviceradar
check_linked_var_lib "$netprobe_unit" /var/lib/serviceradar/netprobe:750
check_final_owners "$netprobe_unit" service:/run/serviceradar/netprobe \
    service:/var/lib/serviceradar/netprobe
check_setgid_cleared "$netprobe_unit" /run/serviceradar/netprobe:750 \
    /var/lib/serviceradar/netprobe:750
