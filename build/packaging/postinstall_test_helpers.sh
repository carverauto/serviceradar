#!/usr/bin/env bash
# Oracle helpers shared by the post-install tests. A test sources this file and
# sets test_root to its scratch root before it calls them.

# Owners that the tests put into the installers in place of "root:root",
# "serviceradar:serviceradar", "root:serviceradar", "nats:nats" and
# "nats:serviceradar". Without root those accounts are the runner's own uid, so the
# recorded chown calls carry these tokens instead.
root_token=held-by-root:held-by-root
service_token=held-by-service:held-by-service
rootgroup_token=held-by-root:held-by-service
nats_token=held-by-nats:held-by-nats
natsgroup_token=held-by-nats:held-by-service

# Rewrites, in an installer on stdin, the directories that hold the shared ones to
# the scratch root, and /bin/pwd to the stand-in for it.
rewrite_trusted_parents() {
    sed -E \
        -e "s#(cd -P|root_path) /(var/lib|var/log|etc)([ )])#\\1 $test_root/\\2\\3#g" \
        -e "s#/bin/pwd#$test_root/bin/entered-pwd#g"
}

# write_entered_pwd [PATH]
# Puts the stand-in for /bin/pwd in the scratch root. Given PATH, it replaces that
# directory by a link to the outside directory just before it answers for a shell that
# is in it.
write_entered_pwd() {
    {
        echo '#!/usr/bin/env bash'
        printf 'test_root=%q\npath=%q\n' "$test_root" "${1:-}"
        cat <<'EOF'
if [[ -n "$path" && ! -L "$path" && "$(/bin/pwd -P)" == "$path" ]]; then
    mv "$path" "$test_root/moved"
    ln -s "$test_root/outside" "$path"
fi
exec /bin/pwd "$@"
EOF
    } > "$test_root/bin/entered-pwd"
    chmod +x "$test_root/bin/entered-pwd"
}

# Prints the owner that the last recorded chown gave a path, counting a recursive
# chown of one of its ancestors.
last_owner() {
    awk -v path="$1" '
        $2 == path || ($3 == "recursive" && index(path, $2 "/") == 1) { owner = $1 }
        END { print owner }
    ' "$test_root/owners.log"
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

# note_chown ARGUMENT...
# Before a chown runs, records the owner it names for each operand, marked
# recursive when it changes everything below the operand too.
note_chown() {
    local arg owner="" recursive=""
    for arg; do
        [[ "$arg" != -*R* ]] || recursive=recursive
    done
    for arg; do
        [[ "$arg" != -* ]] || continue
        if [[ -z "$owner" ]]; then
            owner="$arg"
        else
            [[ "$arg" != . ]] || arg="$PWD"
            echo "$owner ${arg%/} $recursive" >> "$test_root/owners.log"
        fi
    done
}

# note_target NAME ARGUMENT...
# Before a chown or chmod runs, records each file it names: for "." the directory the
# command is in, otherwise the operand, marked recursive when it changes everything
# below the operand too.
note_target() {
    local name="$1" arg recursive="" skipped=""
    shift
    for arg; do
        [[ "$arg" != -*R* ]] || recursive=recursive
    done
    for arg; do
        [[ "$arg" != -* ]] || continue
        if [[ -z "$skipped" ]]; then
            skipped=1
            continue
        fi
        [[ "$arg" != . ]] || arg="$(env pwd -P)"
        echo "$name ${arg%/} $recursive" >> "$test_root/changes.log"
    done
}

# Puts a stand-in for chown or chmod in the scratch root that notes where each
# change lands, the file it names, and for chown the owner it names, before it makes
# the change.
write_landing_guard() {
    {
        echo '#!/usr/bin/env bash'
        printf 'test_root=%q\n' "$test_root"
        declare -f landing_target note_landing note_target note_chown
        printf 'note_landing %q "$@"\n' "$1"
        printf 'note_target %q "$@"\n' "$1"
        if [[ "$1" == chown ]]; then
            echo 'note_chown "$@"'
        fi
        printf 'exec %q "$@"\n' "$(command -v "$1")"
    } > "$test_root/bin/$1"
    chmod +x "$test_root/bin/$1"
}
