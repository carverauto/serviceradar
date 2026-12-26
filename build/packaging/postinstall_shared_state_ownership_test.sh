#!/usr/bin/env bash
set -euo pipefail

agent_postinstall="$1"
nats_postinstall="$2"
agent_launcher="$3"

agent_spec="$4"

test_root="$(cd -P "${TEST_TMPDIR:-/tmp}" && pwd)/agent_seed_test_$$"
trap 'chmod -R u+w "$test_root" 2>/dev/null || true; rm -rf "$test_root"' EXIT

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

# Fails when a chown or chmod of the last run reached a file through a link.
assert_nothing_landed() {
    if [[ -e "$test_root/landed.log" ]]; then
        echo "$1 changed a file through a link:" >&2
        cat "$test_root/landed.log" >&2
        exit 1
    fi
}

prepare_fixture() {
    chmod -R u+w "$test_root" 2>/dev/null || true
    rm -rf "$test_root"
    mkdir -p "$test_root/bin" "$test_root/usr/local/lib/serviceradar/agent"
    cat > "$test_root/usr/local/lib/serviceradar/agent/serviceradar-agent-seed" <<'EOF'
#!/bin/sh
printf 'agent-started:%s\n' "$*"
EOF
    chmod 0755 "$test_root/usr/local/lib/serviceradar/agent/serviceradar-agent-seed"

    for command in getent useradd groupadd systemctl sudo semanage restorecon; do
        printf '#!/bin/sh\nexit 0\n' > "$test_root/bin/$command"
        chmod +x "$test_root/bin/$command"
    done
    printf '#!/bin/sh\nprintf "Disabled\\n"\n' > "$test_root/bin/getenforce"
    chmod +x "$test_root/bin/getenforce"
    for command in chown chmod; do
        {
            echo '#!/usr/bin/env bash'
            printf 'test_root=%q\n' "$test_root"
            declare -f landing_target note_landing
            printf 'note_landing %q "$@"\nexec %q "$@"\n' "$command" "$(command -v "$command")"
        } > "$test_root/bin/$command"
        chmod +x "$test_root/bin/$command"
    done

    # Build a test copy of the launcher mapped to $test_root and the current
    # test runner's seed owner UID while keeping the exact launcher logic intact.
    seed_uid="$(stat -c '%u' "$test_root/usr/local/lib/serviceradar/agent/serviceradar-agent-seed")"
    sed \
        -e "s|^RUNTIME_ROOT=\"/var/lib/serviceradar/agent\"$|RUNTIME_ROOT=\"$test_root/var/lib/serviceradar/agent\"|" \
        -e "s|^SEED_BINARY=\"/usr/local/lib/serviceradar/agent/serviceradar-agent-seed\"$|SEED_BINARY=\"$test_root/usr/local/lib/serviceradar/agent/serviceradar-agent-seed\"|" \
        -e "s|if \[ \"\${owner_uid}\" != \"0\" \]; then|if [ \"\${owner_uid}\" != \"${seed_uid}\" ]; then|" \
        "$agent_launcher" > "$test_root/launcher"
    chmod 0755 "$test_root/launcher"
}

runner_owner="$(id -u):$(id -g)"
service_owner="$runner_owner"
if [[ "$(id -u)" == 0 ]]; then
    service_owner=65534:65534
fi

run_agent_postinstall() {
    local target_owner="${1:-$service_owner}"
    sed -e "s|/var/lib/serviceradar|$test_root/var/lib/serviceradar|g" \
        -e "s|/etc/serviceradar|$test_root/etc/serviceradar|g" \
        -e "s|/usr/local/bin/|$test_root/usr/local/bin/|g" \
        -e "s|/usr/lib/serviceradar|$test_root/usr/lib/serviceradar|g" \
        -e "s|serviceradar:serviceradar|$target_owner|g" \
        -e "s|root:serviceradar|$runner_owner|g" \
        -e "s|root:root|$runner_owner|g" \
        "$agent_postinstall" > "$test_root/agent_postinstall"
    PATH="$test_root/bin:$PATH" sh "$test_root/agent_postinstall"
}

# 1. Fresh install via postinstall creates versions/ and versions/seed-installed/
#    and allows the launcher to copy and exec the seed binary.
prepare_fixture
run_agent_postinstall "$runner_owner"
for rel in \
    var/lib/serviceradar/agent \
    var/lib/serviceradar/agent/tmp \
    var/lib/serviceradar/agent/versions \
    var/lib/serviceradar/agent/versions/seed-installed; do
    test -d "$test_root/$rel"
    test ! -L "$test_root/$rel"
    [[ "$(stat -c '%a' "$test_root/$rel")" == "755" ]]
done

output="$("$test_root/launcher" --flag-ok)"
[[ "$output" == "agent-started:--flag-ok" ]]
[[ "$(readlink "$test_root/var/lib/serviceradar/agent/current")" == "versions/seed-installed" ]]
test -x "$test_root/var/lib/serviceradar/agent/versions/seed-installed/serviceradar-agent"

# 7.3 first-start spool admission: postinstall provides the agent runtime
# directory writable by the service account but leaves the edge-records leaf
# to the agent, which creates it on first start. Prove the service owner can
# create and write the leaf under the postinstall-provided tree.
prepare_fixture
run_agent_postinstall "$service_owner"
test ! -e "$test_root/var/lib/serviceradar/agent/edge-records"
cat > "$test_root/spool-probe" <<EOF
#!/bin/sh
set -e
mkdir "$test_root/var/lib/serviceradar/agent/edge-records"
printf 'probe\n' > "$test_root/var/lib/serviceradar/agent/edge-records/.first-start-probe"
rm "$test_root/var/lib/serviceradar/agent/edge-records/.first-start-probe"
EOF
chmod +x "$test_root/spool-probe"
if [[ "$(id -u)" == "0" ]]; then
    su -s /bin/sh nobody -c "\"$test_root/spool-probe\""
else
    "$test_root/spool-probe"
fi
test -d "$test_root/var/lib/serviceradar/agent/edge-records"
rmdir "$test_root/var/lib/serviceradar/agent/edge-records"

# 2. Regression test (#6118): when versions/seed-installed is root-owned / not
#    writable by the service user, the launcher must fail loudly with exit code 77
#    (RestartPreventExitStatus) and a clear message naming versions/seed-installed,
#    and upgrading via postinstall must self-heal the directory so the next start
#    succeeds.
prepare_fixture
mkdir -p "$test_root/var/lib/serviceradar/agent/tmp" "$test_root/var/lib/serviceradar/agent/versions/seed-installed"
printf 'stale-new\n' > "$test_root/var/lib/serviceradar/agent/versions/seed-installed/serviceradar-agent.new"

if [[ "$(id -u)" == "0" ]]; then
    chown 65534:65534 \
        "$test_root/var/lib/serviceradar" \
        "$test_root/var/lib/serviceradar/agent" \
        "$test_root/var/lib/serviceradar/agent/tmp" \
        "$test_root/var/lib/serviceradar/agent/versions"
    chown 0:0 "$test_root/var/lib/serviceradar/agent/versions/seed-installed"
    chmod 0755 "$test_root/var/lib/serviceradar/agent/versions/seed-installed"

    set +e
    err_output="$(su -s /bin/sh nobody -c "\"$test_root/launcher\" --check" 2>&1)"
    status=$?
    set -e
else
    chmod 0555 "$test_root/var/lib/serviceradar/agent/versions/seed-installed"

    set +e
    err_output="$("$test_root/launcher" --check 2>&1)"
    status=$?
    set -e
fi

if [[ "$status" -ne 77 ]]; then
    echo "expected launcher exit code 77 on unwritable seed-installed dir, got $status: $err_output" >&2
    exit 1
fi
if [[ "$err_output" != *"FATAL: serviceradar-agent launcher cannot refresh seed runtime"* ]] || \
   [[ "$err_output" != *"versions/seed-installed"* ]]; then
    echo "launcher did not emit expected fatal diagnostic for seed-installed: $err_output" >&2
    exit 1
fi

# Self-heal on upgrade via postinstall.sh.
if [[ "$(id -u)" == "0" ]]; then
    run_agent_postinstall "65534:65534"
    [[ "$(stat -c '%u:%g' "$test_root/var/lib/serviceradar/agent/versions/seed-installed")" == "65534:65534" ]]
    healed_output="$(su -s /bin/sh nobody -c "\"$test_root/launcher\" --healed")"
else
    run_agent_postinstall "$runner_owner"
    [[ "$(stat -c '%a' "$test_root/var/lib/serviceradar/agent/versions/seed-installed")" == "755" ]]
    healed_output="$("$test_root/launcher" --healed)"
fi

[[ "$healed_output" == "agent-started:--healed" ]]
test ! -e "$test_root/var/lib/serviceradar/agent/versions/seed-installed/serviceradar-agent.new"
test -x "$test_root/var/lib/serviceradar/agent/versions/seed-installed/serviceradar-agent"

for rel in agent agent/tmp agent/versions agent/versions/seed-installed; do
    prepare_fixture
    mkdir -p "$test_root/var/lib/serviceradar/$(dirname "$rel")" "$test_root/outside"
    printf 'protected\n' > "$test_root/outside/sentinel"
    chmod 0700 "$test_root/outside"
    before="$(stat -c '%u:%g:%a' "$test_root/outside")"
    ln -s "$test_root/outside" "$test_root/var/lib/serviceradar/$rel"
    if run_agent_postinstall "$runner_owner" > /dev/null 2>&1; then
        echo "postinstall accepted symlinked $rel" >&2
        exit 1
    fi
    set +e
    "$test_root/launcher" > /dev/null 2>&1
    status=$?
    set -e
    [[ "$status" == 77 ]]
    assert_nothing_landed "postinstall with a symlinked $rel"
    [[ "$(stat -c '%u:%g:%a' "$test_root/outside")" == "$before" ]]
    [[ "$(cat "$test_root/outside/sentinel")" == protected ]]
done

# An upgrade hands the cache and endpoint-inventory trees to the service account,
# contents included, and keeps the subdirectory modes the scanner add-on set.
state_dir="$test_root/var/lib/serviceradar"
prepare_fixture
mkdir -p "$state_dir/cache" "$state_dir/endpoint-inventory/spool/runs"
touch "$state_dir/cache/stale.json" "$state_dir/endpoint-inventory/spool/runs/stale.json"
chmod 0700 "$state_dir/cache" "$state_dir/endpoint-inventory"
chmod 0770 "$state_dir/endpoint-inventory/spool"
run_agent_postinstall
[[ "$(stat -c '%u:%g:%a' "$state_dir")" == "$service_owner:755" ]]
[[ "$(stat -c '%u:%g:%a' "$state_dir/cache")" == "$service_owner:755" ]]
[[ "$(stat -c '%u:%g:%a' "$state_dir/endpoint-inventory")" == "$service_owner:750" ]]
[[ "$(stat -c '%u:%g:%a' "$state_dir/endpoint-inventory/spool")" == "$service_owner:770" ]]
for rel in cache/stale.json endpoint-inventory/spool/runs/stale.json \
    endpoint-inventory/profile endpoint-inventory/cache endpoint-inventory/tmp; do
    [[ "$(stat -c '%u:%g' "$state_dir/$rel")" == "$service_owner" ]]
done

prepare_outside_dir() {
    mkdir -p "$test_root/outside"
    printf 'protected\n' > "$test_root/outside/sentinel"
    chmod 0600 "$test_root/outside/sentinel"
    chmod 0700 "$test_root/outside"
    before="$(stat -c '%u:%g:%a' "$test_root/outside")"
    sentinel_before="$(stat -c '%u:%g:%a' "$test_root/outside/sentinel")"
}

assert_outside_dir_unchanged() {
    assert_nothing_landed "postinstall with a symlinked $1"
    if [[ "$(stat -c '%u:%g:%a' "$test_root/outside")" != "$before" ]] || \
       [[ "$(ls -A "$test_root/outside")" != sentinel ]] || \
       [[ "$(stat -c '%u:%g:%a' "$test_root/outside/sentinel")" != "$sentinel_before" ]] || \
       ! printf 'protected\n' | cmp -s - "$test_root/outside/sentinel"; then
        echo "postinstall changed the target of a symlinked $1" >&2
        exit 1
    fi
}

# A symlinked state directory is refused; once it is removed, the next run
# installs the normal tree.
for rel in cache endpoint-inventory endpoint-inventory/profile \
    endpoint-inventory/spool endpoint-inventory/cache endpoint-inventory/tmp; do
    prepare_fixture
    prepare_outside_dir
    mkdir -p "$(dirname "$state_dir/$rel")"
    ln -s "$test_root/outside" "$state_dir/$rel"
    if run_agent_postinstall > "$test_root/install.log" 2>&1; then
        echo "postinstall accepted symlinked $rel" >&2
        exit 1
    fi
    assert_outside_dir_unchanged "$rel"
    [[ "$(cat "$test_root/install.log")" == *"refusing symlinked $state_dir/$rel"* ]]
    rm "$state_dir/$rel"
    run_agent_postinstall
    test -d "$state_dir/$rel"
    test ! -L "$state_dir/$rel"
    [[ "$(stat -c '%u:%g' "$state_dir")" == "$service_owner" ]]
done

# The sidecar configuration directory follows the same rule.
sidecars_dir="$test_root/etc/serviceradar/sidecars"
prepare_fixture
prepare_outside_dir
mkdir -p "$test_root/etc/serviceradar"
ln -s "$test_root/outside" "$sidecars_dir"
if run_agent_postinstall > "$test_root/install.log" 2>&1; then
    echo "postinstall accepted symlinked sidecars" >&2
    exit 1
fi
assert_outside_dir_unchanged sidecars
[[ "$(cat "$test_root/install.log")" == *"refusing symlinked $sidecars_dir"* ]]
rm "$sidecars_dir"
run_agent_postinstall
test -d "$sidecars_dir"
test ! -L "$sidecars_dir"
[[ "$(stat -c '%u:%g:%a' "$sidecars_dir")" == "$service_owner:750" ]]

# The checker configuration directories are created or kept with the mode they
# have, given to the service account with their contents, and never reached
# through a link.
checkers_dir="$test_root/etc/serviceradar/checkers"
prepare_fixture
mkdir -p "$test_root/reference"
mkdir "$test_root/reference/created"
created_mode="$(stat -c '%a' "$test_root/reference/created")"
run_agent_postinstall
for dir in "$checkers_dir" "$checkers_dir/sweep"; do
    test -d "$dir"
    test ! -L "$dir"
    [[ "$(stat -c '%u:%g:%a' "$dir")" == "$service_owner:$created_mode" ]]
done

prepare_fixture
mkdir -p "$checkers_dir/sweep"
printf '{}\n' > "$checkers_dir/sweep/sweep.json"
chmod 0700 "$checkers_dir"
chmod 0750 "$checkers_dir/sweep"
run_agent_postinstall
[[ "$(stat -c '%u:%g:%a' "$checkers_dir")" == "$service_owner:700" ]]
[[ "$(stat -c '%u:%g:%a' "$checkers_dir/sweep")" == "$service_owner:750" ]]
[[ "$(stat -c '%u:%g' "$checkers_dir/sweep/sweep.json")" == "$service_owner" ]]
[[ "$(cat "$checkers_dir/sweep/sweep.json")" == '{}' ]]

# While sweep is prepared nobody but root can change entries in checkers, whatever
# mode checkers had; it gets that mode back afterwards.
real_chown_command="$(command -v chown)"
for start_mode in 777 775; do
    prepare_fixture
    mkdir -p "$checkers_dir/sweep"
    chmod "0$start_mode" "$checkers_dir"
    cat > "$test_root/bin/chown" <<EOF
#!/bin/sh
for arg; do last="\$arg"; done
if [ "\$last" = "$checkers_dir/sweep" ]; then
    stat -c '%a' "$checkers_dir" >> "$test_root/checkers-modes.log"
fi
exec "$real_chown_command" "\$@"
EOF
    chmod +x "$test_root/bin/chown"
    run_agent_postinstall
    test -s "$test_root/checkers-modes.log"
    while read -r locked; do
        if (( 0$locked & 022 )); then
            echo "checkers was $locked while sweep was prepared" >&2
            exit 1
        fi
    done < "$test_root/checkers-modes.log"
    [[ "$(stat -c '%u:%g:%a' "$checkers_dir")" == "$service_owner:$start_mode" ]]
done

for rel in checkers checkers/sweep; do
    prepare_fixture
    prepare_outside_dir
    mkdir -p "$(dirname "$test_root/etc/serviceradar/$rel")"
    ln -s "$test_root/outside" "$test_root/etc/serviceradar/$rel"
    if run_agent_postinstall > "$test_root/install.log" 2>&1; then
        echo "postinstall accepted symlinked $rel" >&2
        exit 1
    fi
    assert_outside_dir_unchanged "$rel"
    [[ "$(cat "$test_root/install.log")" == *"refusing symlinked $test_root/etc/serviceradar/$rel"* ]]
    rm "$test_root/etc/serviceradar/$rel"
    run_agent_postinstall
    test -d "$test_root/etc/serviceradar/$rel"
    test ! -L "$test_root/etc/serviceradar/$rel"
done

# A linked agent.json is refused before anything uses it; a real file is accepted.
agent_config="$test_root/etc/serviceradar/agent.json"
prepare_fixture
prepare_outside_dir
mkdir -p "$test_root/etc/serviceradar"
ln -s "$test_root/outside/sentinel" "$agent_config"
if run_agent_postinstall > "$test_root/install.log" 2>&1; then
    echo "postinstall accepted symlinked agent.json" >&2
    exit 1
fi
assert_outside_dir_unchanged agent.json
[[ "$(cat "$test_root/install.log")" == *"refusing symlinked $agent_config"* ]]
rm "$agent_config"
printf '%s\n' '{"agent_id":"example-agent"}' > "$agent_config"
run_agent_postinstall
test ! -L "$agent_config"
[[ "$(stat -c '%u:%g' "$agent_config")" == "$service_owner" ]]
[[ "$(cat "$agent_config")" == '{"agent_id":"example-agent"}' ]]

# Once the state root belongs to the service account again, its entries can be
# replaced at any time. Replace one at that moment: the rest of the script must
# not reach through it.
for rel in cache endpoint-inventory; do
    prepare_fixture
    prepare_outside_dir
    mv "$test_root/bin/chown" "$test_root/bin/guarded-chown"
    cat > "$test_root/bin/chown" <<EOF
#!/bin/sh
set -e
releasing=no
for arg; do
    shift
    if [ "\$arg" = service-account ]; then
        arg="$service_owner"
        releasing=yes
    fi
    set -- "\$@" "\$arg"
done
"$test_root/bin/guarded-chown" "\$@"
if [ "\$releasing" = yes ] && [ "\$arg" = "$state_dir" ]; then
    rm -rf "$state_dir/$rel"
    ln -s "$test_root/outside" "$state_dir/$rel"
fi
EOF
    chmod +x "$test_root/bin/chown"
    run_agent_postinstall service-account
    if [[ ! -L "$state_dir/$rel" ]]; then
        echo "postinstall never returned the state root to the service account" >&2
        exit 1
    fi
    assert_outside_dir_unchanged "$rel"
done

prepare_fixture
chmod 0777 "$test_root/usr/local/lib/serviceradar/agent/serviceradar-agent-seed"
set +e
"$test_root/launcher" > /dev/null 2>&1
status=$?
set -e
[[ "$status" == 78 ]]

for installer in "$agent_postinstall" "$nats_postinstall" "$agent_spec"; do
    for link in none agent agent/tmp agent/versions agent/versions/seed-installed; do
        if [[ "$installer" != "$agent_postinstall" && "$installer" != "$agent_spec" && "$link" != none ]]; then
            continue
        fi
        prepare_fixture
        mkdir -p "$test_root/bin" "$test_root/etc/serviceradar/checkers" \
            "$test_root/var/lib/serviceradar/agent/tmp" "$test_root/var/lib/serviceradar/agent/versions/seed-installed" \
            "$test_root/var/lib/serviceradar/protected" "$test_root/usr/local/bin"
        for file in usr/local/bin/serviceradar-agent usr/local/bin/serviceradar-agent-updater; do
            touch "$test_root/$file"
        done
        sentinel="$test_root/var/lib/serviceradar/protected"
        printf 'protected\n' > "$sentinel/sentinel"
        chmod 0700 "$sentinel"
        before="$(stat -c '%u:%g:%a' "$sentinel")"
        protected_paths=("$sentinel")
        if [[ "$link" == none ]]; then
            for rel in agent agent/tmp agent/versions agent/versions/seed-installed; do
                protected="$test_root/var/lib/serviceradar/$rel/protected"
                mkdir "$protected"
                chmod 0700 "$protected"
                printf 'protected\n' > "$protected/sentinel"
                protected_paths+=("$protected")
            done
            if [[ "$installer" != "$agent_spec" ]]; then
                protected="$test_root/etc/serviceradar/protected"
                mkdir "$protected"
                chmod 0700 "$protected"
                printf 'protected\n' > "$protected/sentinel"
                protected_paths+=("$protected")
            fi
        fi
        if [[ "$link" != none ]]; then
            rm -rf "$test_root/var/lib/serviceradar/$link"
            ln -s "$sentinel" "$test_root/var/lib/serviceradar/$link"
        fi
        for command in getent useradd groupadd systemctl sudo semanage restorecon; do
            printf '#!/bin/sh\nexit 0\n' > "$test_root/bin/$command"
            chmod +x "$test_root/bin/$command"
        done
        printf '#!/bin/sh\nprintf "Disabled\\n"\n' > "$test_root/bin/getenforce"
        chmod +x "$test_root/bin/getenforce"
        if [[ "$installer" == "$agent_spec" ]]; then
            awk '/^%post$/ { active=1; next } /^%preun/ { active=0 } active && !/^%systemd_post/ { print }' "$installer" > "$test_root/body"
        else
            cp "$installer" "$test_root/body"
        fi
        sed -e "s|/var/lib/serviceradar|$test_root/var/lib/serviceradar|g" \
            -e "s|/var/lib/nats|$test_root/var/lib/nats|g" \
            -e "s|/var/log/nats|$test_root/var/log/nats|g" \
            -e "s|/etc/serviceradar|$test_root/etc/serviceradar|g" \
            -e "s|/usr/local/bin/|$test_root/usr/local/bin/|g" \
            -e "s|/usr/lib/serviceradar|$test_root/usr/lib/serviceradar|g" \
            -e "s|/etc/nats|$test_root/etc/nats|g" \
            -e "s|/lib/systemd/system|$test_root/lib/systemd/system|g" \
            -e "s|serviceradar:serviceradar|$service_owner|g" \
            -e "s|nats:serviceradar|$runner_owner|g" \
            -e "s|root:serviceradar|$runner_owner|g" \
            -e "s|root:root|$runner_owner|g" \
            "$test_root/body" > "$test_root/installer"
        set +e
        PATH="$test_root/bin:$PATH" sh "$test_root/installer" 2 > "$test_root/install.log" 2>&1
        status=$?
        set -e
        if [[ "$link" == none ]]; then
            if [[ "$status" != 0 ]]; then cat "$test_root/install.log"; exit 1; fi
            if [[ "$installer" == "$agent_postinstall" || "$installer" == "$agent_spec" ]]; then
                for rel in agent agent/tmp agent/versions agent/versions/seed-installed; do
                    [[ "$(stat -c '%u:%g:%a' "$test_root/var/lib/serviceradar/$rel")" == "$service_owner:755" ]]
                done
            fi
        else
            [[ "$status" != 0 ]]
        fi
        assert_nothing_landed "$installer with link $link"
        for protected in "${protected_paths[@]}"; do
            [[ "$(stat -c '%u:%g:%a' "$protected")" == "$before" ]]
            [[ "$(cat "$protected/sentinel")" == protected ]]
        done
    done
done

# Agent upgrade keeps the enrolled host-trust record root-owned and leaves the
# runtime certificate directory writable by the service account.
prepare_fixture
mkdir -p "$test_root/etc/serviceradar/certs" "$test_root/etc/serviceradar/host-trust" "$test_root/usr/local/bin"
printf '%s\n' '{"agent_id":"runtime-agent","partition":"runtime-partition"}' > "$test_root/etc/serviceradar/agent.json"
printf '%s\n' 'runtime-ca' > "$test_root/etc/serviceradar/certs/ca-chain.pem"
printf '%s\n' 'original-cert' > "$test_root/etc/serviceradar/certs/component.pem"
printf '%s' '{"agent_id":"trust-agent","partition":"edge-a"}' > "$test_root/etc/serviceradar/host-trust/identity.json"
printf '%s\n' 'synthetic-ca' > "$test_root/etc/serviceradar/host-trust/ca.pem"
chmod 0750 "$test_root/etc/serviceradar/certs"
if [[ "$(id -u)" == 0 ]]; then
    chown -R 65534:65534 "$test_root/etc/serviceradar/certs" "$test_root/etc/serviceradar/agent.json"
fi
run_agent_postinstall "$service_owner"
[[ "$(cat "$test_root/etc/serviceradar/host-trust/identity.json")" == '{"agent_id":"trust-agent","partition":"edge-a"}' ]]
[[ "$(cat "$test_root/etc/serviceradar/host-trust/ca.pem")" == synthetic-ca ]]
[[ "$(stat -c '%a' "$test_root/etc/serviceradar/certs")" == 750 ]]
printf '%s\n' 'renewed-cert' > "$test_root/etc/serviceradar/certs/component.pem"
[[ "$(cat "$test_root/etc/serviceradar/certs/component.pem")" == renewed-cert ]]
[[ "$(stat -c '%a' "$test_root/etc/serviceradar")" == 755 ]]
if [[ "$(id -u)" == 0 ]]; then
    [[ "$(stat -c '%u' "$test_root/etc/serviceradar/host-trust/identity.json")" == 0 ]]
    [[ "$(stat -c '%u' "$test_root/etc/serviceradar/host-trust")" == 0 ]]
    [[ "$(stat -c '%u' "$test_root/etc/serviceradar/agent.json")" == 65534 ]]
    [[ "$(stat -c '%u' "$test_root/etc/serviceradar/certs")" == 65534 ]]
fi
prepare_fixture
mkdir -p "$test_root/etc/serviceradar" "$test_root/outside"
ln -s "$test_root/outside" "$test_root/etc/serviceradar/host-trust"
if run_agent_postinstall "$service_owner" >/dev/null 2>&1; then
    echo "postinstall accepted symlinked host-trust" >&2
    exit 1
fi
assert_nothing_landed "postinstall with a symlinked host-trust"

# RPM spec %post must refuse a symlinked /etc/serviceradar or host-trust before
# enable, start, try-restart, or the systemd transaction hook.
run_agent_spec_post() {
    local transaction="$1"
    awk '
        /^%post$/ { active=1; next }
        /^%preun/ { active=0 }
        active && /^%systemd_post/ { print "systemd_post_hook"; next }
        active { print }
    ' "$agent_spec" > "$test_root/body"
    sed -e "s|/var/lib/serviceradar|$test_root/var/lib/serviceradar|g" \
        -e "s|/etc/serviceradar|$test_root/etc/serviceradar|g" \
        -e "s|/usr/local/bin/|$test_root/usr/local/bin/|g" \
        -e "s|/usr/lib/serviceradar|$test_root/usr/lib/serviceradar|g" \
        -e "s|serviceradar:serviceradar|$service_owner|g" \
        -e "s|root:serviceradar|$runner_owner|g" \
        -e "s|root:root|$runner_owner|g" \
        "$test_root/body" > "$test_root/installer"
    set +e
    PATH="$test_root/bin:$PATH" sh "$test_root/installer" "$transaction" >"$test_root/install.log" 2>&1
    status=$?
    set -e
}

for trust_link in /etc/serviceradar /etc/serviceradar/host-trust; do
    for transaction in 1 2; do
        prepare_fixture
        mkdir -p "$test_root/outside" "$test_root/usr/local/bin"
        printf 'protected\n' > "$test_root/outside/sentinel"
        chmod 0700 "$test_root/outside"
        before="$(stat -c '%u:%g:%a' "$test_root/outside")"
        if [[ "$trust_link" == /etc/serviceradar/host-trust ]]; then
            mkdir -p "$test_root/etc/serviceradar"
        else
            mkdir -p "$test_root/etc"
        fi
        ln -s "$test_root/outside" "$test_root$trust_link"
        cat > "$test_root/bin/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\n' "\$*" >> "$test_root/service-actions.log"
exit 0
EOF
        cat > "$test_root/bin/systemd_post_hook" <<EOF
#!/bin/sh
printf 'systemd_post %s\n' "\$*" >> "$test_root/service-actions.log"
exit 0
EOF
        chmod +x "$test_root/bin/systemctl" "$test_root/bin/systemd_post_hook"
        : > "$test_root/service-actions.log"
        run_agent_spec_post "$transaction"
        if [[ "$status" == 0 ]]; then
            echo "spec postinstall accepted symlinked $trust_link during transaction $transaction" >&2
            cat "$test_root/install.log" >&2
            exit 1
        fi
        if [[ -s "$test_root/service-actions.log" ]]; then
            echo "spec postinstall changed service state before refusing $trust_link during transaction $transaction" >&2
            cat "$test_root/service-actions.log" >&2
            exit 1
        fi
        assert_nothing_landed "spec postinstall with a symlinked $trust_link"
        [[ "$(stat -c '%u:%g:%a' "$test_root/outside")" == "$before" ]]
        [[ "$(cat "$test_root/outside/sentinel")" == protected ]]
        if [[ "$(cat "$test_root/install.log")" != *"refusing symlinked ${test_root}${trust_link}"* ]]; then
            echo "spec postinstall did not refuse symlinked $trust_link during transaction $transaction" >&2
            cat "$test_root/install.log" >&2
            exit 1
        fi
    done
done

# A directory whose mode the script tightens while it holds it gets that mode back
# when the script stops early, so a rerun sees the original mode.
profile_dir="$test_root/var/lib/serviceradar/endpoint-inventory/profile"
prepare_fixture
prepare_outside_dir
mkdir -p "$profile_dir"
chmod 2770 "$profile_dir"
[[ "$(stat -c '%a' "$profile_dir")" == 2770 ]]
ln -s "$test_root/outside" "$test_root/var/lib/serviceradar/endpoint-inventory/spool"
if run_agent_postinstall > "$test_root/install.log" 2>&1; then
    echo "postinstall accepted symlinked endpoint-inventory/spool" >&2
    exit 1
fi
assert_outside_dir_unchanged endpoint-inventory/spool
[[ "$(stat -c '%a' "$profile_dir")" == 2770 ]]
rm "$test_root/var/lib/serviceradar/endpoint-inventory/spool"
run_agent_postinstall
[[ "$(stat -c '%u:%g:%a' "$profile_dir")" == "$service_owner:2770" ]]

prepare_fixture
prepare_outside_dir
mkdir -p "$checkers_dir/sweep"
chmod 0775 "$checkers_dir"
chmod 0770 "$checkers_dir/sweep"
ln -s "$test_root/outside/sentinel" "$test_root/etc/serviceradar/agent.json"
if run_agent_postinstall > "$test_root/install.log" 2>&1; then
    echo "postinstall accepted symlinked agent.json" >&2
    exit 1
fi
assert_outside_dir_unchanged agent.json
[[ "$(stat -c '%a' "$checkers_dir")" == 775 ]]
[[ "$(stat -c '%a' "$checkers_dir/sweep")" == 770 ]]
rm "$test_root/etc/serviceradar/agent.json"
run_agent_postinstall
[[ "$(stat -c '%u:%g:%a' "$checkers_dir")" == "$service_owner:775" ]]
[[ "$(stat -c '%u:%g:%a' "$checkers_dir/sweep")" == "$service_owner:770" ]]

# Without root the service and root accounts are the same uid, so the agent script
# runs with tokens for them and stand-ins that record each chown. Every change below
# a shared directory must happen while root holds the directory it is in, and each
# prepared path must end with the owner the package gives it.
root_token=held-by-root:held-by-root
service_token=held-by-service:held-by-service
rootgroup_token=held-by-root:held-by-service
service_real="$service_owner"
rootgroup_real="$(id -u):${service_owner#*:}"

last_owner() {
    awk -v path="$1" '
        $2 == path || ($3 == "recursive" && index(path, $2 "/") == 1) { owner = $1 }
        END { print owner }
    ' "$test_root/owners.log"
}

record_command() {
    local name="$1" real="$2" arg path shared dir recursive="" nofollow="" owner=""
    local -a args=()
    shift 2
    for arg; do
        [[ "$arg" != -*R* ]] || recursive=recursive
        [[ "$arg" != -*h* ]] || nofollow=1
    done
    for arg; do
        [[ "$arg" == /* ]] || continue
        path="${arg%/}"
        for shared in "$test_root/etc/serviceradar" "$test_root/var/lib/serviceradar"; do
            [[ "$path" == "$shared"/* ]] || continue
            dir="$(dirname "$path")"
            if [[ "$(last_owner "$dir")" != "$root_token" ]] ||
                (( 0$(stat -c '%a' "$dir") & 022 )); then
                echo "$name $path" >> "$test_root/unheld.log"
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
            else
                echo "$owner ${arg%/} $recursive" >> "$test_root/owners.log"
            fi
        fi
        args+=("$arg")
    done
    exec "$real" "${args[@]}"
}

prepare_fixture
state_dir="$test_root/var/lib/serviceradar"
etc_dir="$test_root/etc/serviceradar"
mkdir -p "$state_dir/agent/versions/seed-installed" "$state_dir/cache" \
    "$state_dir/endpoint-inventory/spool" "$etc_dir/checkers/sweep" "$etc_dir/sidecars" \
    "$etc_dir/host-trust" "$test_root/usr/local/bin"
touch "$state_dir/cache/stale.json" "$state_dir/endpoint-inventory/spool/stale.json" \
    "$etc_dir/checkers/sweep/sweep.json" "$etc_dir/sidecars/sidecar.json"
printf '%s\n' '{"agent_id":"example-agent"}' > "$etc_dir/agent.json"
printf '#!/bin/sh\n' > "$test_root/usr/local/bin/serviceradar-agent-updater"
chmod 0755 "$test_root/usr/local/bin/serviceradar-agent-updater"
chmod 0775 "$etc_dir" "$state_dir" "$state_dir/endpoint-inventory"
chmod 0777 "$etc_dir/checkers"
chmod 2770 "$state_dir/endpoint-inventory/spool"
: > "$test_root/owners.log"
for command in chown chmod mkdir; do
    {
        echo '#!/usr/bin/env bash'
        printf '%s=%q\n' test_root "$test_root" root_token "$root_token" \
            service_token "$service_token" rootgroup_token "$rootgroup_token" \
            root_real "$runner_owner" service_real "$service_real" rootgroup_real "$rootgroup_real"
        declare -f last_owner record_command
        printf 'record_command %q %q "$@"\n' "$command" "$(command -v "$command")"
    } > "$test_root/bin/$command"
    chmod +x "$test_root/bin/$command"
done
sed -e "s|/var/lib/serviceradar|$test_root/var/lib/serviceradar|g" \
    -e "s|/etc/serviceradar|$test_root/etc/serviceradar|g" \
    -e "s|/usr/local/bin/|$test_root/usr/local/bin/|g" \
    -e "s|/usr/lib/serviceradar|$test_root/usr/lib/serviceradar|g" \
    -e "s|serviceradar:serviceradar|$service_token|g" \
    -e "s|root:serviceradar|$rootgroup_token|g" \
    -e "s|root:root|$root_token|g" \
    "$agent_postinstall" > "$test_root/agent_postinstall"
PATH="$test_root/bin:$PATH" sh "$test_root/agent_postinstall" > "$test_root/install.log" 2>&1 || {
    cat "$test_root/install.log" >&2
    exit 1
}
if [[ -e "$test_root/unheld.log" ]]; then
    echo "postinstall changed paths the service account could replace:" >&2
    cat "$test_root/unheld.log" >&2
    exit 1
fi
for spec in \
    service:/var/lib/serviceradar \
    service:/var/lib/serviceradar/agent \
    service:/var/lib/serviceradar/agent/tmp \
    service:/var/lib/serviceradar/agent/versions \
    service:/var/lib/serviceradar/agent/versions/seed-installed \
    service:/var/lib/serviceradar/cache \
    service:/var/lib/serviceradar/cache/stale.json \
    service:/var/lib/serviceradar/endpoint-inventory \
    service:/var/lib/serviceradar/endpoint-inventory/profile \
    service:/var/lib/serviceradar/endpoint-inventory/spool \
    service:/var/lib/serviceradar/endpoint-inventory/spool/stale.json \
    service:/var/lib/serviceradar/endpoint-inventory/cache \
    service:/var/lib/serviceradar/endpoint-inventory/tmp \
    root:/etc/serviceradar \
    service:/etc/serviceradar/agent.json \
    root:/etc/serviceradar/host-trust \
    service:/etc/serviceradar/checkers \
    service:/etc/serviceradar/checkers/sweep \
    service:/etc/serviceradar/checkers/sweep/sweep.json \
    service:/etc/serviceradar/sidecars \
    service:/etc/serviceradar/sidecars/sidecar.json \
    root:/usr/lib/serviceradar/addons \
    rootgroup:/usr/local/bin/serviceradar-agent-updater; do
    path="$test_root${spec#*:}"
    case "${spec%%:*}" in
        service) want="$service_token" ;;
        root) want="$root_token" ;;
        rootgroup) want="$rootgroup_token" ;;
    esac
    got="$(last_owner "$path")"
    case "$path" in
        "$etc_dir"/* | "$state_dir"/*) ;;
        *) got="${got#follows-links:}" ;;
    esac
    if [[ "$got" != "$want" ]]; then
        echo "postinstall left $path to ${got:-no owner}, want $want" >&2
        exit 1
    fi
done
[[ "$(stat -c '%a' "$etc_dir/checkers")" == 777 ]]
[[ "$(stat -c '%a' "$state_dir/endpoint-inventory/spool")" == 2770 ]]

# Every directory below a shared root is a path the package prepares, so root must
# take each one over, without following a link, before anything else changes it.
while IFS= read -r dir; do
    first="$(awk -v path="$dir" '$2 == path { print $1; exit }' "$test_root/owners.log")"
    if [[ "$first" != "$root_token" ]]; then
        echo "postinstall did not take $dir for root first (first owner: ${first:-none})" >&2
        exit 1
    fi
done < <(find "$state_dir" "$etc_dir" -type d)

# A restoration that fails does not stop the others, and the script then fails.
prepare_fixture
mkdir -p "$profile_dir" "$test_root/var/lib/serviceradar/endpoint-inventory/spool"
chmod 2770 "$profile_dir"
failing_spool="$test_root/var/lib/serviceradar/endpoint-inventory/spool"
real_chmod_command="$(command -v chmod)"
cat > "$test_root/bin/chmod" <<EOF
#!/bin/sh
if [ "\$#" = 2 ] && [ "\$2" = "$failing_spool" ] && [ "\$1" != go-w ]; then
    exit 1
fi
exec "$real_chmod_command" "\$@"
EOF
chmod +x "$test_root/bin/chmod"
if run_agent_postinstall > "$test_root/install.log" 2>&1; then
    echo "postinstall succeeded although a mode could not be given back" >&2
    exit 1
fi
[[ "$(stat -c '%a' "$profile_dir")" == 2770 ]]
