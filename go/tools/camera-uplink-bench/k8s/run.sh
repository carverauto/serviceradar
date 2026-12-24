#!/usr/bin/env bash
# Runs the camera uplink bench in a namespace of its own. ../README.md has the runs.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: run.sh setup | run <kind> <result.json> | render <kind> | clean

kinds: generator-only  rtsp-only  gateway  upload  agent
Required: KUBE_CONTEXT, BENCH_IMAGE, GATEWAY_IMAGE, CORE_IMAGE, GATEWAY_NODE,
CORE_NODE, GENERATOR_NODE, and AGENT_NODE for agent and rtsp-only.
USAGE
  exit 64
}

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

NAMESPACE="${NAMESPACE:-uplink-bench}"
[[ "$NAMESPACE" =~ ^uplink-bench(-[a-z0-9]+)*$ ]] || { echo "NAMESPACE must start with uplink-bench" >&2; exit 64; }

CAMERAS="${CAMERAS:-250}"
PROFILE="${PROFILE:-uniform}"
BLOCKED_EVERY="${BLOCKED_EVERY:-0}"
STREAMS_PER_CONNECTION="${STREAMS_PER_CONNECTION:-64}"
REFERENCE="${REFERENCE:-0}"
WINDOW_MINUTES="${WINDOW_MINUTES:-10}"
export WINDOW="${WINDOW_MINUTES}m"
# Every pod ends by itself, also when nobody comes back to clean up.
export DEADLINE=$((WINDOW_MINUTES * 60 + 1200))

SCHEDULERS="${SCHEDULERS:-16}"
GATEWAY_CPU="${GATEWAY_CPU:-16}" GATEWAY_MEMORY="${GATEWAY_MEMORY:-16Gi}"
CORE_CPU="${CORE_CPU:-16}" CORE_MEMORY="${CORE_MEMORY:-16Gi}"
AGENT_CPU="${AGENT_CPU:-8}" AGENT_MEMORY="${AGENT_MEMORY:-8Gi}"
GENERATOR_CPU="${GENERATOR_CPU:-8}" GENERATOR_MEMORY="${GENERATOR_MEMORY:-8Gi}"

k() { kubectl --context "${KUBE_CONTEXT:?set KUBE_CONTEXT}" "$@"; }

parameters=(NAMESPACE CAMERAS PROFILE BLOCKED_EVERY STREAMS_PER_CONNECTION REFERENCE WINDOW DEADLINE
  SCHEDULERS GATEWAY_CPU GATEWAY_MEMORY CORE_CPU CORE_MEMORY AGENT_CPU AGENT_MEMORY GENERATOR_CPU
  GENERATOR_MEMORY BENCH_IMAGE GATEWAY_IMAGE CORE_IMAGE GATEWAY_NODE CORE_NODE GENERATOR_NODE AGENT_NODE
  TARGET MODE DRIVER SOURCE_URL GATEWAY_URL RECEIVER AGENT UPLOAD)

# Fills in the parameters of the named manifests; one that is not set is an error.
render_files() {
  local name file text
  for file in "$@"; do
    text="$(<"$here/$file.yaml")"
    for name in "${parameters[@]}"; do
      if [[ "$text" == *"@$name@"* ]]; then
        [[ -n "${!name+set}" ]] || { echo "set $name" >&2; return 1; }
        text="${text//"@$name@"/${!name}}"
      fi
    done
    printf -- '---\n%s\n' "$text"
  done
}

# Sets the parameters that follow from the kind of run, and its manifests.
select_kind() {
  export MODE AGENT UPLOAD SOURCE_URL GATEWAY_URL TARGET DRIVER RECEIVER
  MODE=stream AGENT=false UPLOAD=false SOURCE_URL="" GATEWAY_URL="http://uplink-gateway:9100"
  TARGET=uplink-gateway DRIVER=uplink-generator RECEIVER=uplink-core
  case "$1" in
    generator-only)
      TARGET=uplink-sink GATEWAY_URL="" RECEIVER=uplink-sink
      manifests=(sink generator measure) ;;
    rtsp-only)
      DRIVER=uplink-reader RECEIVER=uplink-reader GATEWAY_URL="" SOURCE_URL="http://uplink-rtsp:9100"
      manifests=(rtsp reader measure) ;;
    gateway) manifests=(core gateway generator measure) ;;
    upload) MODE=upload UPLOAD=true manifests=(core gateway generator measure) ;;
    agent)
      DRIVER=uplink-agent AGENT=true SOURCE_URL="http://uplink-rtsp:9100"
      manifests=(core gateway rtsp agent measure) ;;
    *) usage ;;
  esac
}

require_own_namespace() {
  local label
  label="$(k get namespace "$NAMESPACE" -o 'jsonpath={.metadata.labels.serviceradar\.io/uplink-bench}')"
  [[ "$label" == true ]] || { echo "namespace $NAMESPACE was not made by this script" >&2; exit 1; }
}

setup() {
  if [[ -n "$(k get namespace "$NAMESPACE" --ignore-not-found -o name)" ]]; then
    require_own_namespace
  fi
  local manifests_text
  manifests_text="$(render_files namespace pki)"
  k apply -f - <<<"$manifests_text"
  if [[ -n "${PULL_SECRET_FILE:-}" ]]; then
    k -n "$NAMESPACE" create secret generic uplink-bench-pull --type=kubernetes.io/dockerconfigjson \
      --from-file=.dockerconfigjson="$PULL_SECRET_FILE" --dry-run=client -o yaml | k apply -f -
    k -n "$NAMESPACE" patch serviceaccount default -p '{"imagePullSecrets":[{"name":"uplink-bench-pull"}]}'
    # The certificate pod may have been made before the secret was there.
    k -n "$NAMESPACE" delete pod uplink-pki --ignore-not-found
    k apply -f - <<<"$manifests_text"
  fi
  k -n "$NAMESPACE" wait pod/uplink-pki --for=condition=Ready --timeout=300s
}

stop_load() { k -n "$NAMESPACE" delete pod,service -l uplink-bench-run=true --ignore-not-found >&2; }

run() {
  local kind="$1" result="$2" text phase="" code
  select_kind "$kind"
  text="$(render_files "${manifests[@]}")"
  require_own_namespace
  stop_load
  trap stop_load EXIT
  k apply -f - <<<"$text"
  until [[ "$phase" == Succeeded || "$phase" == Failed ]]; do
    sleep 10
    phase="$(k -n "$NAMESPACE" get pod uplink-measure -o 'jsonpath={.status.phase}')"
  done
  k -n "$NAMESPACE" logs uplink-measure >"$result"
  k -n "$NAMESPACE" get pods -o yaml >"${result%.json}-pods.yaml"
  local pod
  for pod in $(k -n "$NAMESPACE" get pods -l uplink-bench-run=true -o name); do
    k -n "$NAMESPACE" logs "$pod" --all-containers >"${result%.json}-${pod##*/}.log" || true
  done
  code="$(k -n "$NAMESPACE" get pod uplink-measure -o 'jsonpath={.status.containerStatuses[0].state.terminated.exitCode}')"
  case "$code" in
    0) echo "$kind: pass" ;;
    2) echo "$kind: middle" ;;
    3) echo "$kind: stop" ;;
    *) echo "$kind: inconclusive (exit code ${code:-none})" ;;
  esac
  return "${code:-1}"
}

clean() {
  require_own_namespace
  k delete namespace "$NAMESPACE"
}

case "${1:-}" in
  setup) setup ;;
  run) [[ $# -eq 3 ]] || usage; run "$2" "$3" ;;
  render) [[ $# -eq 2 ]] || usage; select_kind "$2"; render_files namespace pki "${manifests[@]}" ;;
  clean) clean ;;
  *) usage ;;
esac
