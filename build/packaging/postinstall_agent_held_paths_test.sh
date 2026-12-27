#!/usr/bin/env bash
# Runs the agent's post-install script in a scratch root. Every change below a shared
# directory must happen while root holds the directory it is in, act on the directory
# the script entered, and end with the owner and mode the package gives.
set -euo pipefail

agent_postinstall="$1"
# shellcheck source=build/packaging/postinstall_test_helpers.sh
source "$2"
# shellcheck source=build/packaging/postinstall_installer_harness.sh
source "$3"

state=/var/lib/serviceradar
etc=/etc/serviceradar
inventory=$state/endpoint-inventory

agent_upgrade_tree() {
    mkdir -p "$test_root$state/agent/versions/seed-installed" "$test_root$state/cache" \
        "$test_root$inventory/spool" "$test_root$inventory/profile" \
        "$test_root$etc/checkers/sweep" "$test_root$etc/sidecars" "$test_root$etc/host-trust"
    touch "$test_root$state/cache/stale.json" "$test_root$inventory/spool/stale.json" \
        "$test_root$etc/checkers/sweep/sweep.json" "$test_root$etc/sidecars/sidecar.json"
    printf '%s\n' '{"agent_id":"example-agent"}' > "$test_root$etc/agent.json"
    printf '#!/bin/sh\n' > "$test_root/usr/local/bin/serviceradar-agent-updater"
    chmod 0755 "$test_root/usr/local/bin/serviceradar-agent-updater"
    chmod 0775 "$test_root$inventory"
    chmod 0777 "$test_root$etc/checkers"
    # The scanner add-on's unit gives its directories this mode.
    chmod 2770 "$test_root$inventory/spool" "$test_root$inventory/profile"
}
prepare_tree=agent_upgrade_tree

check_mode() {
    [[ "$(stat -c '%a' "$test_root$1")" == "$2" ]] ||
        fail "$agent_postinstall left $1 as $(stat -c '%a' "$test_root$1"), want $2"
}

check_shared_dirs_held "$agent_postinstall" root:755 service:755
check_mode $etc/checkers 777
check_mode $inventory/spool 2770

# Every directory below a shared root but certs, which the package leaves alone, is a
# path the package prepares, so root must take it over before anything else changes it.
while IFS= read -r dir; do
    first="$(awk -v path="$dir" '$2 == path { print $1; exit }' "$test_root/owners.log")"
    [[ "$first" == "$root_token" ]] ||
        fail "postinstall did not take $dir for root first (first owner: ${first:-none})"
done < <(find "$test_root$state" "$test_root$etc" -type d ! -path "$test_root$etc/certs")

check_final_owners "$agent_postinstall" \
    service:$state service:$state/agent service:$state/agent/tmp \
    service:$state/agent/versions service:$state/agent/versions/seed-installed \
    service:$state/cache service:$state/cache/stale.json \
    service:$inventory service:$inventory/profile service:$inventory/spool \
    service:$inventory/spool/stale.json service:$inventory/cache service:$inventory/tmp \
    root:$etc service:$etc/agent.json root:$etc/host-trust \
    service:$etc/checkers service:$etc/checkers/sweep \
    service:$etc/checkers/sweep/sweep.json \
    service:$etc/sidecars service:$etc/sidecars/sidecar.json \
    root:/usr/lib/serviceradar/addons \
    rootgroup:/usr/local/bin/serviceradar-agent-updater

check_exchanged_while_entered "$agent_postinstall" $state/agent/tmp
check_linked_var_lib "$agent_postinstall" $state/agent/versions/seed-installed:755 \
    $inventory:750

# A unit start can give endpoint-inventory back to its owner while its subdirectories
# are locked, and an entry there can then be exchanged. Do that after the last lock:
# what the link points to must not get the saved mode of profile.
prepare_recorded_root
mv "$test_root/bin/chmod" "$test_root/bin/recorded-chmod"
cat > "$test_root/bin/chmod" <<EOF
#!/usr/bin/env bash
"$test_root/bin/recorded-chmod" "\$@" || exit
if [[ "\$1" == go-w && "\$PWD" == "$test_root$inventory/tmp" ]]; then
    mv "$test_root$inventory/profile" "$test_root/moved"
    ln -s "$test_root/outside" "$test_root$inventory/profile"
fi
EOF
chmod +x "$test_root/bin/chmod"
if run_recorded "$agent_postinstall"; then
    fail "$agent_postinstall went on after endpoint-inventory/profile was exchanged"
fi
[[ -L "$test_root$inventory/profile" ]] || fail "endpoint-inventory/profile was never exchanged"
outside_unchanged || fail "$agent_postinstall followed the link that replaced profile"
check_mode $inventory/spool 2770

# TERM while the subdirectories are locked: they get their modes back.
for run_shell in "${sh_shells[@]}"; do
    run_until_term "$agent_postinstall" mkdir $inventory/tmp
    check_mode $inventory/profile 2770
    check_mode $inventory/spool 2770
done
