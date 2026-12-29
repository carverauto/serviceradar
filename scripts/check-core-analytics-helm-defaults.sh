#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART_DIR="${ROOT_DIR}/helm/serviceradar"

if [[ -n "${HELM_BIN:-}" ]]; then
  HELM_CMD=("${HELM_BIN}")
elif command -v helm >/dev/null 2>&1; then
  HELM_CMD=(helm)
else
  HELM_CMD=("${ROOT_DIR}/scripts/run-helm.sh")
fi

tmp_root="${ROOT_DIR}/.helm-defaults-check"
mkdir -p "${tmp_root}"
tmpdir="$(mktemp -d "${tmp_root}/run.XXXXXXXX")"
trap 'rm -rf "${tmpdir}"; rmdir "${tmp_root}" 2>/dev/null || true' EXIT

legacy_values="${tmpdir}/legacy-values.yaml"
cat >"${legacy_values}" <<'YAML'
core:
  eventWriter: {}
  anomalyDetectionConfig: {}
  capacityForecasting: {}
  capacityForecastConfig: {}
YAML

render_env() {
  local output_file="$1"
  shift

  "${HELM_CMD[@]}" template serviceradar "${CHART_DIR}" \
    --show-only templates/core.yaml \
    --set global.imageTag="v1.0.0" \
    "$@" >"${output_file}"
}

inspect_core_env() {
  local rendered="$1"
  local mode="$2"
  local name="$3"
  local expected="${4:-}"

  python3 - "$rendered" "$mode" "$name" "$expected" <<'PY'
import sys
import yaml

path, mode, wanted_name, wanted_value = sys.argv[1:5]

with open(path, "r", encoding="utf-8") as fh:
    docs = [doc for doc in yaml.safe_load_all(fh) if isinstance(doc, dict)]

deployments = [
    doc
    for doc in docs
    if doc.get("kind") == "Deployment"
    and (doc.get("metadata") or {}).get("name") == "serviceradar-core"
]
if len(deployments) != 1:
    print(
        f"expected 1 Deployment/serviceradar-core, found {len(deployments)}",
        file=sys.stderr,
    )
    sys.exit(1)

containers = (
    ((deployments[0].get("spec") or {}).get("template") or {}).get("spec") or {}
).get("containers") or []
core_containers = [c for c in containers if isinstance(c, dict) and c.get("name") == "core-elx"]
if len(core_containers) != 1:
    print(
        f"expected 1 core-elx container in Deployment/serviceradar-core, found {len(core_containers)}",
        file=sys.stderr,
    )
    sys.exit(1)

env_entries = core_containers[0].get("env") or []
matches = [
    entry
    for entry in env_entries
    if isinstance(entry, dict) and str(entry.get("name")) == wanted_name
]

if mode == "absent":
    if matches:
        print(f"unexpected env {wanted_name} on core-elx", file=sys.stderr)
        sys.exit(1)
    sys.exit(0)

if len(matches) != 1:
    print(
        f"expected exactly 1 env {wanted_name} on core-elx, found {len(matches)}",
        file=sys.stderr,
    )
    sys.exit(1)

entry = matches[0]
if "value" not in entry or "valueFrom" in entry:
    print(f"env {wanted_name} on core-elx must use literal value", file=sys.stderr)
    sys.exit(1)

actual = "" if entry["value"] is None else str(entry["value"])
if actual != wanted_value:
    print(
        f"{wanted_name}: expected {wanted_value!r}, got {actual!r}",
        file=sys.stderr,
    )
    sys.exit(1)
PY
}

assert_env() {
  inspect_core_env "$1" "present" "$2" "$3"
}

assert_env_absent() {
  inspect_core_env "$1" "absent" "$2"
}

check_default_render() {
  local rendered="${tmpdir}/default.yaml"

  render_env "${rendered}"

  assert_env "${rendered}" "TELEMETRY_WRITER_ENABLED" "true"
  assert_env_absent "${rendered}" "EVENT_WRITER_ENABLED"
  assert_env_absent "${rendered}" "ANOMALY_ANALYSIS_CONSUMER_ENABLED"
  assert_env "${rendered}" "SERVICERADAR_ANOMALY_METRIC_CLASS_OVERRIDES_JSON" '{"cpu":{"drift_mode":"deseasonalized_only"},"disk":{"drift_mode":"off"},"icmp":{"drift_mode":"off"},"interface":{"drift_mode":"deseasonalized_only"},"memory":{"drift_mode":"deseasonalized_only"},"other":{"drift_mode":"off"},"red":{}}'
  assert_env "${rendered}" "SERVICERADAR_CAPACITY_FORECASTING_ENABLED" "true"
  assert_env "${rendered}" "SERVICERADAR_CAPACITY_FORECASTING_MIN_POINTS" "72"
  assert_env "${rendered}" "SERVICERADAR_CAPACITY_FORECAST_CONFIG_METRIC_CLASS_OVERRIDES_JSON" '{"cpu":{},"disk":{},"flow":{},"interface":{},"memory":{}}'
}

check_legacy_missing_values_render() {
  local rendered="${tmpdir}/legacy.yaml"

  render_env "${rendered}" -f "${legacy_values}"

  assert_env "${rendered}" "TELEMETRY_WRITER_ENABLED" "true"
  assert_env_absent "${rendered}" "EVENT_WRITER_ENABLED"
  assert_env "${rendered}" "SERVICERADAR_CAPACITY_FORECASTING_ENABLED" "true"
  assert_env "${rendered}" "SERVICERADAR_CAPACITY_FORECASTING_MIN_POINTS" "72"
}

check_demo_render() {
  local rendered="${tmpdir}/demo.yaml"

  render_env "${rendered}" -f "${CHART_DIR}/values-demo.yaml"

  assert_env "${rendered}" "TELEMETRY_WRITER_ENABLED" "true"
  assert_env_absent "${rendered}" "EVENT_WRITER_ENABLED"
  assert_env "${rendered}" "SERVICERADAR_CAPACITY_FORECASTING_ENABLED" "true"
  assert_env "${rendered}" "SERVICERADAR_CAPACITY_FORECASTING_MIN_POINTS" "72"
}

check_default_render
check_legacy_missing_values_render
check_demo_render

echo "core analytics Helm defaults are safe"
