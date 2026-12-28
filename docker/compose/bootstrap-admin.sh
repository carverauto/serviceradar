#!/bin/sh
set -eu
umask 077

ADMIN_DIR="/etc/serviceradar/admin"
ADMIN_PASSWORD_FILE="${ADMIN_DIR}/admin-password"
RELEASE_COOKIE_FILE="${ADMIN_DIR}/release-cookie"
SECRET_KEY_BASE_FILE="${ADMIN_DIR}/secret-key-base"
PLUGIN_STORAGE_SIGNING_SECRET_FILE="${ADMIN_DIR}/plugin-storage-signing-secret"
WEB_NG_METRICS_TOKEN_FILE="${ADMIN_DIR}/web-ng-metrics-token"
# A volume of its own: the TURN relay faces the internet and must not see ADMIN_DIR.
WEBRTC_TURN_DIR="/etc/serviceradar/webrtc-turn"
SIGNING_DIR="/etc/serviceradar/onboarding-signing"
ADMIN_EMAIL="${SERVICERADAR_ADMIN_EMAIL:-root@localhost}"
APP_UID="${SERVICERADAR_UID:-10001}"
APP_GID="${SERVICERADAR_GID:-10001}"

mkdir -p "${ADMIN_DIR}" "${WEBRTC_TURN_DIR}" "${SIGNING_DIR}"
chown "${APP_UID}:${APP_GID}" "${ADMIN_DIR}" "${WEBRTC_TURN_DIR}" "${SIGNING_DIR}"
chmod 0750 "${ADMIN_DIR}" "${WEBRTC_TURN_DIR}" "${SIGNING_DIR}"

ensure_secret_file() {
  path="$1"
  generator="$2"
  label="$3"

  if [ -s "${path}" ]; then
    echo "${label} already present at ${path}; preserving"
  else
    value="$(sh -c "${generator}")"
    printf '%s' "${value}" > "${path}"
    echo "Generated ${label} at ${path}"
  fi

  chown "${APP_UID}:${APP_GID}" "${path}"
  chmod 0600 "${path}"
}

ensure_secret_file "${ADMIN_PASSWORD_FILE}" \
  "head -c 24 /dev/urandom | base64 | tr -d '=+/' | head -c 20" \
  "admin password"

ensure_secret_file "${RELEASE_COOKIE_FILE}" \
  "head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'" \
  "release cookie"

ensure_secret_file "${SECRET_KEY_BASE_FILE}" \
  "head -c 48 /dev/urandom | base64 | tr -d '\n'" \
  "Phoenix secret key base"

ensure_secret_file "${PLUGIN_STORAGE_SIGNING_SECRET_FILE}" \
  "head -c 48 /dev/urandom | base64 | tr -d '\n'" \
  "plugin storage signing secret"

ensure_secret_file "${WEB_NG_METRICS_TOKEN_FILE}" \
  "head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'" \
  "web-ng metrics bearer token"

# web-ng derives the verification key from this persistent Ed25519 seed.
ensure_secret_file "${SIGNING_DIR}/seed" \
  "head -c 32 /dev/urandom | base64 | tr -d '\n'" \
  "agent onboarding signing key"

ensure_secret_file "${WEBRTC_TURN_DIR}/shared-secret" \
  "head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'" \
  "WebRTC TURN shared secret"

ADMIN_PASSWORD="$(cat "${ADMIN_PASSWORD_FILE}")"

cat <<EOF_MSG
ServiceRadar admin bootstrap complete

Login:
  Email: ${ADMIN_EMAIL}
  Password: ${ADMIN_PASSWORD}

Credentials saved to ${ADMIN_PASSWORD_FILE}
Additional runtime secrets saved under ${ADMIN_DIR}
EOF_MSG
