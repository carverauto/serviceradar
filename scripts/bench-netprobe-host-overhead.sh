#!/usr/bin/env bash
# Reproducible single-NIC Linux host overhead benchmark for serviceradar-netprobe
# passive DPI asset classification (Phase 0 gate, #7954).
#
# Measures baseline (netprobe disabled / no TC tap) vs active TC tap + Phase 1
# dissectors on one Linux NIC:
#   - iperf3 TCP throughput (Gbps) and delta %
#   - HTTP p99 latency (ms) and delta % (via wrk, hey, or curl fallback)
#   - netprobe CPU% and peak/mean RSS (KiB)
#   - kernel / perf-ring drop counters from /metrics
#
# Usage:
#   scripts/bench-netprobe-host-overhead.sh \
#     --iface eth0 \
#     --iperf-server 192.0.2.20 \
#     --http-url http://192.0.2.20:8080/health \
#     --netprobe-metrics http://127.0.0.1:9090/metrics \
#     --duration 30 \
#     --output /tmp/netprobe-host-bench.json
#
# Only synthetic / lab target addresses should be used; never commit raw logs
# or host identifiers from a live deployment.

set -euo pipefail

IFACE=""
IPERF_SERVER=""
HTTP_URL=""
NETPROBE_METRICS="http://127.0.0.1:9090/metrics"
NETPROBE_PID=""
DURATION=30
OUTPUT=""
PHASE="both"

usage() {
  sed -n '2,23p' "$0"
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --iface) IFACE="$2"; shift 2 ;;
    --iperf-server) IPERF_SERVER="$2"; shift 2 ;;
    --http-url) HTTP_URL="$2"; shift 2 ;;
    --netprobe-metrics) NETPROBE_METRICS="$2"; shift 2 ;;
    --netprobe-pid) NETPROBE_PID="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --phase) PHASE="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) echo "unknown argument: $1" >&2; usage 2 ;;
  esac
done

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "error: this benchmark requires a Linux host with TC/eBPF support" >&2
  exit 1
fi

for cmd in iperf3 python3 curl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: required command not found: $cmd" >&2
    exit 1
  fi
done

if [[ -z "$IFACE" || -z "$IPERF_SERVER" || -z "$HTTP_URL" ]]; then
  echo "error: --iface, --iperf-server, and --http-url are required" >&2
  usage 2
fi

if [[ "$PHASE" != "baseline" && "$PHASE" != "active" && "$PHASE" != "both" ]]; then
  echo "error: --phase must be baseline, active, or both" >&2
  exit 2
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/netprobe-bench.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

read_proc_stat() {
  local pid="$1"
  if [[ -n "$pid" && -r "/proc/${pid}/stat" && -r "/proc/${pid}/status" ]]; then
    local utime stime rss_kb
    read -r utime stime < <(awk '{print $14, $15}' "/proc/${pid}/stat")
    rss_kb="$(awk '/^VmRSS:/ {print $2}' "/proc/${pid}/status")"
    echo "${utime:-0} ${stime:-0} ${rss_kb:-0}"
  else
    echo "0 0 0"
  fi
}

read_drop_counters() {
  local url="$1"
  local body
  body="$(curl -fsS --max-time 3 "$url" 2>/dev/null || true)"
  python3 - "$body" <<'PY'
import json, re, sys
body = sys.argv[1]
drops = {}
for line in body.splitlines():
    if line.startswith("#") or not line.strip():
        continue
    if re.search(r"drop|overflow|lost", line, re.I):
        parts = line.split()
        if len(parts) >= 2:
            try:
                drops[parts[0]] = float(parts[-1])
            except ValueError:
                pass
print(json.dumps(drops))
PY
}

measure_http_p99_ms() {
  local url="$1"
  local dur="$2"
  if command -v wrk >/dev/null 2>&1; then
    wrk -t2 -c16 -d"${dur}s" --latency "$url" >"${WORK_DIR}/http.txt" 2>&1
    python3 - "${WORK_DIR}/http.txt" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"99%\s+([0-9.]+)(us|ms|s)", text)
if not m:
    print("null")
    sys.exit(0)
val, unit = float(m.group(1)), m.group(2)
mult = {"us": 0.001, "ms": 1.0, "s": 1000.0}[unit]
print(f"{val * mult:.3f}")
PY
    return
  fi

  # Fallback: sequential curl probes with Python percentile computation.
  local samples=200
  python3 - "$url" "$samples" <<'PY'
import subprocess, time, sys
url, n = sys.argv[1], int(sys.argv[2])
vals = []
for _ in range(n):
    t0 = time.monotonic()
    res = subprocess.run(
        ["curl", "-fsS", "-o", "/dev/null", "--max-time", "5", url],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    dt = (time.monotonic() - t0) * 1000.0
    if res.returncode == 0:
        vals.append(dt)
if not vals:
    print("null")
else:
    vals.sort()
    idx = max(0, min(len(vals) - 1, int(round(0.99 * (len(vals) - 1)))))
    print(f"{vals[idx]:.3f}")
PY
}

run_sample() {
  local label="$1"
  local out_file="$2"
  local pid="$NETPROBE_PID"
  local clk_tck
  clk_tck="$(getconf CLK_TCK)"

  local drops_before cpu_before
  drops_before="$(read_drop_counters "$NETPROBE_METRICS")"
  cpu_before="$(read_proc_stat "$pid")"

  local iperf_json="${WORK_DIR}/iperf-${label}.json"
  local t_start t_end
  t_start="$(date +%s)"
  iperf3 -c "$IPERF_SERVER" -t "$DURATION" -J >"$iperf_json"
  local http_p99
  http_p99="$(measure_http_p99_ms "$HTTP_URL" "$((DURATION / 2 > 5 ? DURATION / 2 : 5))")"
  t_end="$(date +%s)"

  local cpu_after drops_after
  cpu_after="$(read_proc_stat "$pid")"
  drops_after="$(read_drop_counters "$NETPROBE_METRICS")"

  python3 - "$label" "$iperf_json" "$http_p99" "$cpu_before" "$cpu_after" "$clk_tck" "$((t_end - t_start))" "$drops_before" "$drops_after" "$IFACE" >"$out_file" <<'PY'
import json, sys
label, iperf_path, http_p99, cb, ca, clk, elapsed, db, da = sys.argv[1:10]
iface = sys.argv[10]
iperf = json.load(open(iperf_path))
bps = iperf["end"]["sum_received"]["bits_per_second"]
retrans = iperf["end"]["sum_sent"].get("retransmits", 0)
u0, s0, _ = map(int, cb.split())
u1, s1, rss_kb = map(int, ca.split())
elapsed_s = max(1, int(elapsed))
cpu_pct = ((u1 - u0) + (s1 - s0)) / float(clk) / float(elapsed_s) * 100.0
before = json.loads(db)
after = json.loads(da)
drop_delta = {k: after[k] - before.get(k, 0.0) for k in after}
result = {
    "phase": label,
    "iface": iface,
    "duration_s": elapsed_s,
    "iperf3_gbps": round(bps / 1e9, 4),
    "iperf3_retransmits": retrans,
    "http_p99_ms": None if http_p99 == "null" else float(http_p99),
    "netprobe_cpu_pct": round(cpu_pct, 2),
    "netprobe_rss_kib": rss_kb,
    "drop_counter_deltas": drop_delta,
}
print(json.dumps(result, indent=2))
PY
}

if [[ "$PHASE" == "both" ]]; then
  echo "Running baseline sample (ensure netprobe TC tap is disabled)..."
  run_sample "baseline" "${WORK_DIR}/baseline.json"
  echo "Baseline complete. Enable netprobe TC tap + Phase 1 dissectors, then press Enter to run active sample."
  read -r _
  if [[ -z "$NETPROBE_PID" ]]; then
    echo "Enter netprobe PID (or empty to skip CPU/RSS sampling):"
    read -r NETPROBE_PID
  fi
  run_sample "active" "${WORK_DIR}/active.json"
  python3 - "${WORK_DIR}/baseline.json" "${WORK_DIR}/active.json" >"${WORK_DIR}/summary.json" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
a = json.load(open(sys.argv[2]))
tp_delta = ((a["iperf3_gbps"] - b["iperf3_gbps"]) / b["iperf3_gbps"] * 100.0) if b["iperf3_gbps"] else None
lat_delta = ((a["http_p99_ms"] - b["http_p99_ms"]) / b["http_p99_ms"] * 100.0) if (b["http_p99_ms"] and a["http_p99_ms"] is not None) else None
out = {
    "baseline": b,
    "active": a,
    "deltas": {
        "throughput_pct": None if tp_delta is None else round(tp_delta, 2),
        "http_p99_pct": None if lat_delta is None else round(lat_delta, 2),
    },
}
print(json.dumps(out, indent=2))
PY
  SUMMARY="${WORK_DIR}/summary.json"
else
  run_sample "$PHASE" "${WORK_DIR}/summary.json"
  SUMMARY="${WORK_DIR}/summary.json"
fi

if [[ -n "$OUTPUT" ]]; then
  cp "$SUMMARY" "$OUTPUT"
  echo "Wrote benchmark report to $OUTPUT"
fi
cat "$SUMMARY"
