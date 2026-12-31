#!/usr/bin/env bash
# The release publisher builds every Wasm bundle target and upload_signature_tool
# once with --remote_download_toplevel before authenticating, then invokes
# publish_plugin.sh concurrently with bounded parallelism (no per-plugin
# `bazel run`). Release CI builds with --remote_download_minimal, so omitting
# --remote_download_toplevel would leave missing outputs (v1.4.96).
set -euo pipefail

if [[ -n "${TEST_SRCDIR:-}" && -n "${TEST_WORKSPACE:-}" ]]; then
  repo_root="${TEST_SRCDIR}/${TEST_WORKSPACE}"
else
  repo_root="$(git rev-parse --show-toplevel)"
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

bazel_bin_dir="${tmp_dir}/bazel-bin"
wasm_out_dir="${bazel_bin_dir}/build/wasm_plugins"
mkdir -p "${wasm_out_dir}/upload_signature_tool_" "${tmp_dir}/bin" "${tmp_dir}/.local/bin" "${tmp_dir}/lifecycle/tool/k8s/harbor"
printf '# synthetic capacity endpoint\n' >"${tmp_dir}/lifecycle/tool/k8s/harbor/promote-artifacts.py"

for bundle in first_bundle second_bundle third_bundle; do
  printf 'synthetic zip %s\n' "${bundle}" >"${wasm_out_dir}/${bundle}.zip"
  cat >"${wasm_out_dir}/${bundle}.metadata.json" <<JSON
{
  "plugin_id": "${bundle}",
  "repository_name": "wasm-plugin-${bundle}",
  "artifact_type": "application/test",
  "bundle_media_type": "application/zip",
  "upload_signature_media_type": "application/test-signature"
}
JSON
done

cat >"${wasm_out_dir}/upload_signature_tool_/upload_signature_tool" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '{}\n' >"${out}"
SH
chmod +x "${wasm_out_dir}/upload_signature_tool_/upload_signature_tool"

calls="${tmp_dir}/bazel-calls"
oras_log="${tmp_dir}/oras-calls"
active_count_file="${tmp_dir}/active-count"
max_active_file="${tmp_dir}/max-active"
printf '0\n' >"${active_count_file}"
printf '0\n' >"${max_active_file}"

cat >"${tmp_dir}/bin/git" <<'SH'
#!/usr/bin/env bash
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
SH
chmod +x "${tmp_dir}/bin/git"
ln -sf "${tmp_dir}/bin/git" "${tmp_dir}/.local/bin/git"

cat >"${tmp_dir}/bin/oras" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Serialize counter updates with mkdir lock so bash concurrency stays exact.
lock_dir="${tmp_dir}/counter.lock"
while ! mkdir "\${lock_dir}" 2>/dev/null; do sleep 0.01; done
cur=\$(( \$(cat "${active_count_file}") + 1 ))
printf '%s\n' "\${cur}" >"${active_count_file}"
max="\$(cat "${max_active_file}")"
if ((cur > max)); then printf '%s\n' "\${cur}" >"${max_active_file}"; fi
printf '%s\n' "\$*" >>"${oras_log}"
rmdir "\${lock_dir}"
sleep 0.2
while ! mkdir "\${lock_dir}" 2>/dev/null; do sleep 0.01; done
cur=\$(( \$(cat "${active_count_file}") - 1 ))
printf '%s\n' "\${cur}" >"${active_count_file}"
rmdir "\${lock_dir}"
if [[ "\${FAIL_BUNDLE:-}" != "" && "\$*" == *"\${FAIL_BUNDLE}"* ]]; then
  echo "simulated push failure for \${FAIL_BUNDLE}" >&2
  exit 1
fi
EOF
chmod +x "${tmp_dir}/bin/oras"
ln -sf "${tmp_dir}/bin/oras" "${tmp_dir}/.local/bin/oras"

fake_bazel="${tmp_dir}/bazel"
cat >"${fake_bazel}" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${calls}"
case "\$1" in
  query)
    printf '//build/wasm_plugins:third_bundle_push\n//build/wasm_plugins:first_bundle_push\n//build/wasm_plugins:second_bundle_push\n'
    ;;
  info)
    printf '%s\n' "${bazel_bin_dir}"
    ;;
  cquery)
    printf '%s\n' "${wasm_out_dir}/upload_signature_tool_/upload_signature_tool"
    ;;
esac
EOF
chmod +x "${fake_bazel}"

export BAZEL_BIN="${fake_bazel}"
export HOME="${tmp_dir}"
export PATH="${tmp_dir}/bin:${PATH}"
export HARBOR_LIFECYCLE_DIR="${tmp_dir}/lifecycle"
export OCI_REGISTRY="registry.test"
export OCI_PROJECT="serviceradar-builds"
export PUSH_CONCURRENCY=2
unset BAZEL_BUILD_FLAGS

# 1. --build-only performs one build of all bundle targets + upload_signature_tool.
"${repo_root}/scripts/push_all_wasm_plugins.sh" --build-only >/dev/null
# 2. --dry-run invokes no oras push.
"${repo_root}/scripts/push_all_wasm_plugins.sh" --dry-run --tag v0.0.0-test >/dev/null
if [[ -s "${oras_log}" ]]; then
  echo "--dry-run unexpectedly invoked oras" >&2
  cat "${oras_log}" >&2
  exit 1
fi
# 3. Publish runs one cache-hit build, zero bazel run calls, and bounded parallel pushes.
publish_out="${tmp_dir}/publish.out"
"${repo_root}/scripts/push_all_wasm_plugins.sh" --tag v0.0.0-test >"${publish_out}"

expect_call() {
  if ! grep -qxF -- "$1" "${calls}"; then
    echo "missing bazel call: $1" >&2
    echo "recorded calls:" >&2
    cat "${calls}" >&2
    exit 1
  fi
}

expect_call "build --remote_download_toplevel //build/wasm_plugins:first_bundle //build/wasm_plugins:second_bundle //build/wasm_plugins:third_bundle //build/wasm_plugins:upload_signature_tool"
if grep -q '^run ' "${calls}"; then
  echo "push_all_wasm_plugins.sh unexpectedly invoked bazel run:" >&2
  cat "${calls}" >&2
  exit 1
fi

max_active="$(cat "${max_active_file}")"
if ((max_active < 2 || max_active > 2)); then
  echo "expected bounded concurrency of 2, observed max active=${max_active}" >&2
  exit 1
fi

for bundle in first_bundle second_bundle third_bundle; do
  grep -F "registry.test/serviceradar-builds/wasm-plugin-${bundle}:sha-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,v0.0.0-test" "${oras_log}" >/dev/null
done

# Deterministic sorted output order.
mapfile_lines="$(grep '^==> ' "${publish_out}")"
expected_order="$(printf '==> //build/wasm_plugins:first_bundle_push\n==> //build/wasm_plugins:second_bundle_push\n==> //build/wasm_plugins:third_bundle_push')"
if [[ "${mapfile_lines}" != "${expected_order}" ]]; then
  echo "unexpected output order:" >&2
  printf '%s\n' "${mapfile_lines}" >&2
  exit 1
fi

# 4. A single bundle failure fails the script after waiting for siblings.
: >"${oras_log}"
if FAIL_BUNDLE="second_bundle" "${repo_root}/scripts/push_all_wasm_plugins.sh" --tag v0.0.0-test >"${tmp_dir}/fail.out" 2>"${tmp_dir}/fail.err"; then
  echo "push_all_wasm_plugins.sh succeeded although second_bundle failed" >&2
  exit 1
fi
grep -F "simulated push failure for second_bundle" "${tmp_dir}/fail.err" >/dev/null
grep -F "wasm-plugin-third_bundle" "${oras_log}" >/dev/null

echo "Wasm push targets build once with runfiles and publish concurrently with bounded parallelism"
