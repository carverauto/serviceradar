#!/usr/bin/env bash
set -euo pipefail

creds_dir="/etc/serviceradar/creds"
seed_dir="/seed/creds"

base_bootstrap_complete() {
  [ -f "${creds_dir}/operator.jwt" ] &&
  [ -f "${creds_dir}/system.jwt" ] &&
  [ -f "${creds_dir}/system_account.pub" ] &&
  [ -f "${creds_dir}/system.creds" ] &&
  [ -f "${creds_dir}/platform.creds" ] &&
  [ -f "${creds_dir}/nats.conf" ]
}

bootstrap_complete() {
  base_bootstrap_complete &&
  [ -s "${creds_dir}/core.creds" ] &&
  [ -s "${creds_dir}/bmp-collector.creds" ] &&
  [ -s "${creds_dir}/flow-collector.creds" ] &&
  [ -s "${creds_dir}/log-collector.creds" ] &&
  [ -s "${creds_dir}/trapd.creds" ]
}

persist_operator_metadata() {
  if [[ ! -f "${creds_dir}/operator.seed" ]]; then
    if [[ -n "${NATS_OPERATOR_SEED:-}" ]]; then
      echo "Persisting operator seed to creds volume."
      echo "${NATS_OPERATOR_SEED}" > "${creds_dir}/operator.seed"
    else
      echo "Warning: operator.seed missing and NATS_OPERATOR_SEED not set; NATS account provisioning will fail."
    fi
  fi
  if [[ ! -f "${creds_dir}/system_account.pub" ]] && [[ -n "${NATS_SYSTEM_ACCOUNT_PUBLIC_KEY:-}" ]]; then
    echo "${NATS_SYSTEM_ACCOUNT_PUBLIC_KEY}" > "${creds_dir}/system_account.pub"
  fi
}

fix_runtime_perms() {
  mkdir -p "${creds_dir}"
  find "${creds_dir}" -type d -exec chmod 0755 {} \;

  # Only nats-config-init reads the original scoped credentials. It copies
  # each into the dedicated read-only volume for its collector.
  for path in "${creds_dir}"/*.creds "${creds_dir}"/*.jwt "${creds_dir}"/*.pub "${creds_dir}"/*.conf; do
    if [[ -f "${path}" ]]; then
      case "${path##*/}" in
        core.creds|bmp-collector.creds|flow-collector.creds|log-collector.creds|trapd.creds)
          chmod 0600 "${path}" ;;
        *) chmod 0644 "${path}" ;;
      esac
    fi
  done

  if [[ -f "${creds_dir}/operator.seed" ]]; then
    chmod 0600 "${creds_dir}/operator.seed"
  fi
}

if bootstrap_complete; then
  persist_operator_metadata
  fix_runtime_perms
  echo "NATS creds already present; skipping bootstrap."
  exit 0
fi

if base_bootstrap_complete; then
  persist_operator_metadata
  echo "Existing NATS credentials predate scoped collector credentials; issuing missing collector credentials under the existing platform account."
  serviceradar-cli nats-collector-creds --creds-dir "${creds_dir}"
  fix_runtime_perms
  if ! bootstrap_complete; then
    echo "Failed to populate required scoped collector credentials." >&2
    exit 1
  fi
  exit 0
fi

partial_bootstrap=false
for artifact in operator.jwt system.jwt system_account.pub system.creds platform.creds core.creds flow-collector.creds log-collector.creds trapd.creds nats.conf; do
  if [[ -e "${creds_dir}/${artifact}" ]]; then
    partial_bootstrap=true
    break
  fi
done
if [[ "${partial_bootstrap}" == false ]] && [[ -d "${creds_dir}/jwt" ]] &&
   [[ -n "$(find "${creds_dir}/jwt" -type f -name '*.jwt' -print -quit)" ]]; then
  partial_bootstrap=true
fi
if [[ "${partial_bootstrap}" == true ]]; then
  echo "Detected partial NATS credentials; refusing to rotate account keys and orphan JetStream data. Supply the complete bootstrap artifacts, including scoped collector credentials." >&2
  exit 1
fi

mkdir -p "${creds_dir}"
if [[ -f "${seed_dir}/operator.jwt" ]]; then
  echo "Copying seed NATS creds into volume."
  cp -a "${seed_dir}/." "${creds_dir}/"
  persist_operator_metadata
  if base_bootstrap_complete && ! bootstrap_complete; then
    serviceradar-cli nats-collector-creds --creds-dir "${creds_dir}"
  fi
  fix_runtime_perms
  if ! bootstrap_complete; then
    echo "Seed NATS credentials are incomplete; operator, system, platform, core, bmp-collector, flow-collector, log-collector, trapd, and server config artifacts are all required." >&2
    exit 1
  fi
  exit 0
fi

args=(nats-bootstrap --local --output-dir "${creds_dir}" --operator-name "${NATS_OPERATOR_NAME}" --output json)
if [[ -f "${creds_dir}/operator.seed" ]]; then
  args+=(--import-operator-seed "$(<"${creds_dir}/operator.seed")")
elif [[ -n "${NATS_OPERATOR_SEED:-}" ]]; then
  args+=(--import-operator-seed "${NATS_OPERATOR_SEED}")
fi
serviceradar-cli "${args[@]}"
persist_operator_metadata
fix_runtime_perms
