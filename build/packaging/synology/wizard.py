"""DSM Package Center wizards and hooks for password handoff and data retention."""

import json
import re


DATA_ROOT = "/var/packages/ServiceRadar/var/data"
DATA_KEY_RE = re.compile(r"[a-z0-9][a-z0-9_-]*")
WRITER_VOLUME = "cnpg-credentials"
WRITER_DIR = f"{WRITER_VOLUME}/writer"


def install_ui(*, use_portal=False):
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

    access = (
        "Web Station will serve HTTPS on port 18443. Limit access to trusted networks. "
        "After startup, choose Open in Package Center and sign in as root@localhost."
        if use_portal else "Web access stays local to the NAS on port 18080."
    )
    return json.dumps([{
        "step_title": "ServiceRadar administrator",
        "items": [
            {"desc": "Choose a password for a new root@localhost account. Retained installations keep their previous login."},
            {"desc": access},
            field("wizard_sr_password", "Password"),
            field("wizard_sr_confirm", "Confirm password"),
        ],
    }]).encode()


# DSM exports install_uifile fields only to the install hooks. Validate before
# modifying the project and again before writing. Never echo either input.
def _validate(*, require_upgrade_data):
    upgrade = (
        b"""        [ -d "${SYNOPKG_PKGVAR:?}/data" ] || {
            echo "Earlier named-volume trials require a fresh install." >&2
            exit 1
        }
"""
        if require_upgrade_data
        else b""
    )
    return b"""#!/bin/sh
set -eu
case "${SYNOPKG_PKG_STATUS:?}" in
    UPGRADE)
""" + upgrade + b"""        exit 0 ;;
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


VALIDATE = _validate(require_upgrade_data=False)


def data_keys(services):
    prefix = DATA_ROOT + "/"
    keys = set()
    for service in services.values():
        for mount in service.get("volumes", []):
            if not isinstance(mount, str):
                raise ValueError("invalid DSM data directory")
            if not mount.startswith(prefix):
                continue
            rel = mount[len(prefix):].split(":", 1)[0]
            if rel == WRITER_DIR:
                keys.add(WRITER_VOLUME)
            elif not DATA_KEY_RE.fullmatch(rel):
                raise ValueError("invalid DSM data directory")
            keys.add(rel)
    return sorted(keys)


def postinst(services, *, mode="bundled"):
    if mode not in ("bundled", "native"):
        raise ValueError(f"invalid agent mode: {mode}")
    ordered = data_keys(services)
    return _validate(require_upgrade_data=True) + b"""
umask 077
root="${SYNOPKG_PKGVAR:?}/data"
[ ! -L "$root" ] || exit 1
mkdir -p "$root"
chmod 700 "$root"
for key in """ + " ".join(ordered).encode() + b"""; do
    [ ! -L "$root/$key" ] || exit 1
    [ -d "$root/$key" ] || mkdir -m 755 "$root/$key"
done
dir="$root/bootstrap"
chmod 700 "$dir"
tmp=$(mktemp "$dir/.password.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s' "$password" > "$tmp"
mv -f "$tmp" "$dir/admin-password"
marker="$root/.agent-mode"
[ ! -L "$marker" ] || exit 1
if [ ! -e "$marker" ]; then
    tmp=$(mktemp "$root/.agent-mode.XXXXXX")
    printf '%s\\n' """ + mode.encode() + b""" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$marker"
fi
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
        f"{DATA_ROOT}/bootstrap:/bootstrap",
    ])
    worker["working_dir"] = "/"
    worker["command"] = ["sh", "/dsm-bootstrap.sh"]


def uninstall_ui():
    return json.dumps([{
        "step_title": "Uninstall ServiceRadar",
        "items": [{
            "type": "singleselect",
            "desc": "Choose what happens to your monitoring data.",
            "subitems": [
                {"key": "wizard_sr_keep", "defaultValue": True,
                 "desc": "Keep data and the existing administrator login for reinstallation."},
                {"key": "wizard_sr_delete", "defaultValue": False,
                 "desc": "Permanently delete databases, history, configuration, credentials and keys. "
                         "This cannot be undone."},
            ],
        }],
    }]).encode()


# DSM removes PKGTMP before postuninst. Rename the private tree without
# traversing database directories owned by container users.
PREUNINST = b"""#!/bin/sh
set -eu
[ "${SYNOPKG_PKG_STATUS:-}" = UNINSTALL ] || exit 0
[ "${wizard_sr_delete:-}" = true ] || exit 0
[ "${wizard_sr_keep:-}" = false ] || exit 0
data="${SYNOPKG_PKGVAR:?}/data"
tmp="${SYNOPKG_PKGTMP:?}"
dest="$tmp/serviceradar-delete"
if [ ! -d "$data" ] || [ -L "$data" ] || [ ! -d "$tmp" ] || [ -L "$tmp" ] ||
   [ -e "$dest" ] || [ -L "$dest" ]; then
    echo "Cannot verify ServiceRadar storage for removal." >&2
    exit 1
fi
source_dev=$(stat -c %d "$data")
target_dev=$(stat -c %d "$tmp")
[ "$source_dev" = "$target_dev" ] || exit 1
mv -T "$data" "$dest"
[ -d "$dest" ] && [ ! -e "$data" ] || exit 1
"""
