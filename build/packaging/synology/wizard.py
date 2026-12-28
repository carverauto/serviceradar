"""DSM Package Center first-install password handoff to config-updater."""

import json


def install_ui():
    def field(key, label):
        return {
            "type": "password",
            "subitems": [{
                "key": key,
                "desc": label,
                "validator": {
                    "allowBlank": False,
                    "regex": {
                        "expr": "/^[!-~][ -~]{10,70}[!-~]$/",
                        "errorText": "Use 12-72 printable ASCII characters without outer spaces.",
                    },
                },
            }],
        }

    return json.dumps([{
        "step_title": "ServiceRadar administrator",
        "items": [
            {"desc": "Choose the first login password for root@localhost."},
            field("wizard_sr_password", "Password"),
            field("wizard_sr_confirm", "Confirm password"),
        ],
    }]).encode()


# DSM exports install_uifile fields only to the install hooks. Validate before
# modifying the project and again before writing. Never echo either input.
VALIDATE = b"""#!/bin/sh
set -eu
case "${SYNOPKG_PKG_STATUS:?}" in
    UPGRADE) exit 0 ;;
    INSTALL) ;;
    *) exit 1 ;;
esac
export LC_ALL=C
password=${wizard_sr_password:-}
confirm=${wizard_sr_confirm:-}
unset wizard_sr_password wizard_sr_confirm

fail() {
    printf '%s\\n' "$1" >&2
    if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
        printf '%s\\n' "$1" > "$SYNOPKG_TEMP_LOGFILE"
    fi
    exit 1
}

case "$password" in
    *[![:print:]]*|" "*|*" ") fail "Use printable ASCII without leading or trailing spaces." ;;
esac
[ "${#password}" -ge 12 ] && [ "${#password}" -le 72 ] || fail "Use 12-72 characters."
[ "$password" = "$confirm" ] || fail "The administrator passwords do not match."
"""

POSTINST = VALIDATE + b"""
umask 077
dir="${SYNOPKG_PKGVAR:-/var/packages/ServiceRadar/var}/bootstrap"
mkdir -p "$dir"
chmod 700 "$dir"
tmp=$(mktemp "$dir/.password.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s' "$password" > "$tmp"
mv -f "$tmp" "$dir/admin-password"
"""

# The Alpine task runs at / with only its existing volumes and the private
# staging directory. Keep the release's initialization of all other secrets.
BOOTSTRAP = b"""#!/bin/sh
set -eu
umask 077
staged=bootstrap/admin-password
dest=etc/serviceradar/admin/admin-password
if [ ! -s "$dest" ]; then
    if [ ! -s "$staged" ]; then
        echo "Missing administrator password. Complete the DSM install wizard." >&2
        exit 1
    fi
    tmp=$(mktemp "$dest.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    cat "$staged" > "$tmp"
    mv -f "$tmp" "$dest"
fi
rm -f "$staged"
# The original Compose bootstrap prints the credential even on restarts.
if ! sh ./bootstrap-admin.sh >/dev/null 2>&1; then
    echo "ServiceRadar administrator bootstrap failed." >&2
    exit 1
fi
echo "ServiceRadar administrator bootstrap complete."
"""


def configure_worker(files, worker):
    files["serviceradar/dsm-bootstrap.sh"] = BOOTSTRAP
    worker["volumes"].extend([
        "./dsm-bootstrap.sh:/dsm-bootstrap.sh:ro",
        "/var/packages/ServiceRadar/var/bootstrap:/bootstrap",
    ])
    worker["working_dir"] = "/"
    worker["command"] = ["sh", "/dsm-bootstrap.sh"]
