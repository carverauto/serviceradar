#!/usr/bin/env bash
# Runs the post-install scripts of the add-on and collector packages in a scratch root.
# Each must leave the target of a symbolic link alone, refuse a link at a path it
# prepares by name, and otherwise end with the documented owners and modes.
set -euo pipefail

bumblebee_postinstall="$1"
template_postinstall="$2"
faker_postinstall="$3"
flow_postinstall="$4"
log_postinstall="$5"
profiler_postinstall="$6"
trapd_postinstall="$7"
datasvc_postinstall="$8"
sync_postinstall="$9"
# shellcheck source=build/packaging/postinstall_test_helpers.sh
source "${10}"
# shellcheck source=build/packaging/postinstall_installer_harness.sh
source "${11}"

# The modes that /etc/serviceradar starts with in the failure cases: open to its group,
# and closed to others. A stopped installer gives back exactly the mode it found.
start_modes=(775 750)

# An installer that stops while it holds /etc/serviceradar gives it back.
check_given_back_when_stopped() {
    local installer="$1" start
    for start in "${start_modes[@]}"; do
        prepare_recorded_root
        chmod "$start" "$test_root/etc/serviceradar"
        printf '#!/bin/sh\nexit 1\n' > "$test_root/bin/find"
        if run_recorded "$installer"; then
            fail "$installer ignored a failed command"
        fi
        check_parent_restored "$installer" "$test_root/etc/serviceradar" "$start"
    done
}

# The last step hands /etc/serviceradar to the service account with mode 755. When
# that fails, the installer gives back the owner and the mode it found.
check_given_back_when_handoff_fails() {
    local installer="$1" tree="$test_root/etc/serviceradar" start
    for start in "${start_modes[@]}"; do
        prepare_recorded_root
        chmod "$start" "$tree"
        if fail_command=chmod fail_operand="$tree" fail_argument=755 run_recorded "$installer"; then
            fail "$installer went on after it could not hand $tree over"
        fi
        grep -q -x -F "chmod 755 ." "$test_root/commands.log" ||
            fail "$installer never tried to hand $tree over"
        check_parent_restored "$installer" "$tree" "$start"
    done
}

# TERM can arrive just after the handoff changed the mode, before the installer has
# finished it. The installer then gives back the owner and the mode it found.
check_given_back_on_term_after_handoff() {
    local installer="$1" tree="$test_root/etc/serviceradar" start
    for start in "${start_modes[@]}"; do
        prepare_recorded_root
        chmod "$start" "$tree"
        if signal_command=chmod signal_operand="$tree" signal_argument=755 signal_after=1 \
            run_recorded "$installer"; then
            fail "$installer went on after TERM"
        fi
        [[ -e "$test_root/signalled" ]] || fail "$installer never tried to hand $tree over"
        check_parent_restored "$installer" "$tree" "$start"
    done
}

# A directory below /etc/serviceradar that cannot be taken over stops the
# installer before anything below that directory changes.
check_directory_lock_failure() {
    local installer="$1" tree="$test_root/etc/serviceradar" failing start
    for failing in chown chmod; do
        for start in "${start_modes[@]}"; do
            prepare_recorded_root
            chmod "$start" "$tree"
            if fail_command="$failing" fail_operand="$tree/certs" run_recorded "$installer"; then
                fail "$installer went on after $failing failed on $tree/certs"
            fi
            grep -q -x -F "$failing -h $root_token $tree/certs" "$test_root/commands.log" ||
                grep -q -x -F "$failing 755 $tree/certs" "$test_root/commands.log" ||
                fail "$installer never tried $failing on $tree/certs"
            if grep -F -e "$tree/certs/" -e " -R " "$test_root/commands.log" >&2; then
                fail "$installer changed entries below $tree/certs after $failing failed on it"
            fi
            check_parent_restored "$installer" "$tree" "$start"
        done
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

# The add-on binary is prepared in the scratch root, not on the host.
check_addon_binary() {
    local installer="$1" binary="$test_root/usr/local/lib/serviceradar/bin/$2"
    prepare_root
    run_installer "$installer" || fail "$installer failed on a clean host"
    [[ "$(describe "$binary")" == "$runner_uid:$runner_gid:755" ]] ||
        fail "$installer left $binary as $(describe "$binary")"
}

# check_first_install INSTALLER "MISSING..." PATH:MODE...
# The package can be the first one on a host: without the MISSING directories it
# creates them, and ends with PATH as a directory with MODE.
check_first_install() {
    local installer="$1" missing spec path
    prepare_root
    for missing in $2; do
        rm -rf "${test_root:?}$missing"
    done
    run_installer "$installer" || fail "$installer failed on a host without $2"
    shift 2
    for spec; do
        path="$test_root${spec%:*}"
        [[ -d "$path" && "$(stat -c '%a' "$path")" == "${spec##*:}" ]] ||
            fail "$installer did not create ${spec%:*} with mode ${spec##*:}"
    done
}

# check_given_back_on_term INSTALLER PARENT COMMAND OPERAND
# TERM arrives while the installer holds PARENT, and it gives PARENT back.
check_given_back_on_term() {
    local run_shell
    for run_shell in "${sh_shells[@]}"; do
        run_until_term "$1" "$3" "$4"
        check_parent_restored "$1" "$test_root$2"
    done
}

# The service can create entries in /etc/serviceradar from the moment it starts.
check_given_back_before_start() {
    local installer="$1"
    prepare_recorded_root
    {
        echo '#!/usr/bin/env bash'
        printf 'test_root=%q\n' "$test_root"
        declare -f last_owner
        cat <<'EOF'
if [[ "$1" == start ]]; then
    etc="$test_root/etc/serviceradar"
    echo "$(last_owner "$etc") $(stat -c '%a' "$etc")" >> "$test_root/started.log"
fi
EOF
    } > "$test_root/bin/systemctl"
    run_recorded "$installer" || fail "$installer failed with a recorded start"
    [[ "$(cat "$test_root/started.log")" == "$service_uid:$service_gid 775" ]] ||
        fail "$installer started its service while /etc/serviceradar was '$(cat "$test_root/started.log")'"
}

both_shared="/etc/serviceradar /var/lib/serviceradar"
bumblebee=/var/lib/serviceradar/bumblebee
bumblebee_upgrade_tree() {
    make_open_dirs "$bumblebee" "$bumblebee"/{cache,catalog,profile,spool,spool/runs,tmp}
}
check_installer "$bumblebee_postinstall" \
    "root:$bumblebee:770" "root:$bumblebee/cache:770" "root:$bumblebee/catalog:770" \
    "root:$bumblebee/profile:770" "root:$bumblebee/spool:750" \
    "root:$bumblebee/spool/runs:750" "root:$bumblebee/tmp:770" \
    root:/etc/serviceradar/bumblebee-scan.json:640
check_shared_dirs_held "$bumblebee_postinstall" saved saved
prepare_tree=bumblebee_upgrade_tree check_shared_dirs_held "$bumblebee_postinstall" saved saved
check_first_install "$bumblebee_postinstall" "$both_shared" /etc/serviceradar:755 \
    /var/lib/serviceradar:755 "$bumblebee:770" "$bumblebee/spool/runs:750"
check_given_back_on_term "$bumblebee_postinstall" /var/lib/serviceradar mkdir "$bumblebee"
check_linked_var_lib "$bumblebee_postinstall" "$bumblebee:770" "$bumblebee/spool/runs:750"
check_exchanged_while_entered "$bumblebee_postinstall" "$bumblebee"
check_exchanged_after_lock "$bumblebee_postinstall" "$bumblebee/spool" go-w "$bumblebee/spool"
check_linked_parent "$bumblebee_postinstall" /var/lib/serviceradar /etc/serviceradar
check_addon_binary "$bumblebee_postinstall" serviceradar-bumblebee-scan
check_final_owners "$bumblebee_postinstall" \
    "rootgroup:$bumblebee" "rootgroup:$bumblebee/cache" "rootgroup:$bumblebee/catalog" \
    "rootgroup:$bumblebee/profile" "rootgroup:$bumblebee/spool" \
    "rootgroup:$bumblebee/spool/runs" "rootgroup:$bumblebee/tmp" \
    rootgroup:/etc/serviceradar/bumblebee-scan.json \
    root:/usr/local/lib/serviceradar/bin/serviceradar-bumblebee-scan
check_setgid_cleared "$bumblebee_postinstall" "$bumblebee:770" "$bumblebee/spool:750"

addon=/var/lib/serviceradar/example-addon
template_upgrade_tree() {
    make_open_dirs "$addon" "$addon/spool"
}
check_installer "$template_postinstall" \
    "root:$addon:750" "root:$addon/spool:750" \
    root:/etc/serviceradar/serviceradar-addon-example.json:640
check_shared_dirs_held "$template_postinstall" saved saved
prepare_tree=template_upgrade_tree check_shared_dirs_held "$template_postinstall" saved saved
check_first_install "$template_postinstall" "$both_shared" /etc/serviceradar:755 \
    /var/lib/serviceradar:755 "$addon:750" "$addon/spool:750"
check_given_back_on_term "$template_postinstall" /var/lib/serviceradar mkdir "$addon"
check_exchanged_while_entered "$template_postinstall" "$addon"
check_exchanged_after_lock "$template_postinstall" "$addon" go-w "$addon"
check_linked_parent "$template_postinstall" /var/lib/serviceradar /etc/serviceradar
check_addon_binary "$template_postinstall" serviceradar-addon-example
check_final_owners "$template_postinstall" \
    "rootgroup:$addon" "rootgroup:$addon/spool" \
    rootgroup:/etc/serviceradar/serviceradar-addon-example.json \
    root:/usr/local/lib/serviceradar/bin/serviceradar-addon-example
check_setgid_cleared "$template_postinstall" "$addon:750" "$addon/spool:750"

check_installer "$faker_postinstall" service:/var/lib/serviceradar/faker:755
check_shared_dirs_held "$faker_postinstall" untouched saved
check_first_install "$faker_postinstall" "$both_shared" /etc/serviceradar:755 \
    /var/lib/serviceradar:755 /var/lib/serviceradar/faker:755
tree_walk=1 check_exchanged_while_entered "$faker_postinstall" /var/lib/serviceradar/faker
check_linked_parent "$faker_postinstall" /var/lib/serviceradar /etc/serviceradar
check_final_owners "$faker_postinstall" service:/var/lib/serviceradar/faker \
    service:/var/log/serviceradar

check_installer "$flow_postinstall" service:/etc/serviceradar/flow-collector.json:644
check_shared_dirs_held "$flow_postinstall" saved service:775
check_given_back_before_start "$flow_postinstall"
# The package brings its file in /etc/serviceradar, but not /var/lib/serviceradar.
check_first_install "$flow_postinstall" /var/lib/serviceradar /var/lib/serviceradar:755
check_exchanged_while_entered "$flow_postinstall" /etc/serviceradar
check_linked_parent "$flow_postinstall" /var/lib/serviceradar /etc/serviceradar
check_final_owners "$flow_postinstall" service:/var/log/serviceradar \
    service:/var/lib/serviceradar service:/usr/local/bin/serviceradar-flow-collector \
    service:/etc/serviceradar/flow-collector.json

eval "$(declare -f prepare_root | sed '1s/^prepare_root/harness_prepare_root/')"
prepare_root() {
    harness_prepare_root
    touch "$test_root/etc/serviceradar/flowgger.toml" "$test_root/etc/serviceradar/otel.toml"
}

check_installer "$log_postinstall" \
    service:/etc/serviceradar/log-collector.toml:644 \
    service:/etc/serviceradar/flowgger.toml:644 \
    service:/etc/serviceradar/otel.toml:644
check_shared_dirs_held "$log_postinstall" saved untouched
check_given_back_before_start "$log_postinstall"
check_exchanged_while_entered "$log_postinstall" /etc/serviceradar
check_linked_parent "$log_postinstall" /etc/serviceradar
check_final_owners "$log_postinstall" service:/var/log/serviceradar \
    service:/usr/local/bin/serviceradar-log-collector \
    service:/etc/serviceradar/log-collector.toml \
    service:/etc/serviceradar/flowgger.toml \
    service:/etc/serviceradar/otel.toml

check_installer "$profiler_postinstall" service:/etc/serviceradar/profiler.toml:644
check_shared_dirs_held "$profiler_postinstall" saved untouched
check_given_back_before_start "$profiler_postinstall"
check_exchanged_while_entered "$profiler_postinstall" /etc/serviceradar
check_linked_parent "$profiler_postinstall" /etc/serviceradar
check_final_owners "$profiler_postinstall" service:/etc/serviceradar/profiler.toml

check_installer "$trapd_postinstall" service:/etc/serviceradar/trapd.json:644
check_shared_dirs_held "$trapd_postinstall" saved untouched
check_given_back_before_start "$trapd_postinstall"
check_exchanged_while_entered "$trapd_postinstall" /etc/serviceradar
check_linked_parent "$trapd_postinstall" /etc/serviceradar
check_final_owners "$trapd_postinstall" service:/var/log/serviceradar \
    service:/usr/local/bin/serviceradar-trapd service:/etc/serviceradar/trapd.json

check_config_tree "$datasvc_postinstall"
tree_walk=1 check_shared_dirs_held "$datasvc_postinstall" service:755 untouched
check_first_install "$datasvc_postinstall" "$both_shared" /etc/serviceradar:755 \
    /var/lib/serviceradar:755
check_given_back_on_term "$datasvc_postinstall" /etc/serviceradar find /etc/serviceradar
check_given_back_when_stopped "$datasvc_postinstall"
check_directory_lock_failure "$datasvc_postinstall"
check_given_back_when_handoff_fails "$datasvc_postinstall"
check_given_back_on_term_after_handoff "$datasvc_postinstall"
check_exchanged_while_entered "$datasvc_postinstall" /etc/serviceradar
check_linked_parent "$datasvc_postinstall" /var/lib/serviceradar /etc/serviceradar
check_final_owners "$datasvc_postinstall" service:/etc/serviceradar \
    service:/etc/serviceradar/trapd.json service:/etc/serviceradar/certs \
    service:/etc/serviceradar/certs/entry.pem

check_config_tree "$sync_postinstall"
component_dir=dusk tree_walk=1 \
    check_shared_dirs_held "$sync_postinstall" service:755 untouched
component_dir=dusk check_first_install "$sync_postinstall" "$both_shared" \
    /etc/serviceradar:755 /etc/serviceradar/checkers:755 /var/lib/serviceradar:755
check_given_back_on_term "$sync_postinstall" /etc/serviceradar find /etc/serviceradar
check_given_back_when_stopped "$sync_postinstall"
check_directory_lock_failure "$sync_postinstall"
check_given_back_when_handoff_fails "$sync_postinstall"
check_given_back_on_term_after_handoff "$sync_postinstall"
check_exchanged_while_entered "$sync_postinstall" /etc/serviceradar
check_linked_parent "$sync_postinstall" /var/lib/serviceradar /etc/serviceradar
component_dir=dusk check_final_owners "$sync_postinstall" service:/etc/serviceradar \
    service:/etc/serviceradar/trapd.json service:/etc/serviceradar/certs \
    service:/etc/serviceradar/certs/entry.pem service:/etc/serviceradar/checkers
