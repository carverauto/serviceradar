#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" -ne 1 ]]; then
  echo "usage: $0 <check-native-addon-version-bumps.sh>" >&2
  exit 2
fi

guard_source="$1"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/native-addon-version-gate.XXXXXX")"
trap 'rm -rf "${fixture}" "${fixture}-corrupt"' EXIT

expect_failure() {
  local expected="$1" output
  shift

  if output="$("$@" 2>&1)"; then
    echo "error: command unexpectedly passed: $*" >&2
    exit 1
  fi

  if ! grep -Fq "${expected}" <<<"${output}"; then
    echo "error: expected failure did not contain: ${expected}" >&2
    echo "${output}" >&2
    exit 1
  fi
}

mkdir -p \
  "${fixture}/addons/anomaly-addon" \
  "${fixture}/addons/rdp-adapter" \
  "${fixture}/rust/anomaly-addon/src/tests" \
  "${fixture}/addons/otel-collector" \
  "${fixture}/addons/gnmi-collector" \
  "${fixture}/addons/bmp-collector" \
  "${fixture}/addons/flow-collector" \
  "${fixture}/addons/trapd" \
  "${fixture}/addons/log-collector" \
  "${fixture}/addons/nats-leaf" \
  "${fixture}/addons/bumblebee-scan" \
  "${fixture}/go/cmd/nats-leaf-addon" \
  "${fixture}/go/pkg/bumblebee" \
  "${fixture}/rust/rdp-adapter" \
  "${fixture}/rust/rdp-connector-probe" \
  "${fixture}/rust/otel-addon" \
  "${fixture}/rust/otel/src" \
  "${fixture}/rust/gnmi-addon" \
  "${fixture}/rust/gnmi-collector/src" \
  "${fixture}/rust/bmp-collector-addon" \
  "${fixture}/rust/bmp-collector/src" \
  "${fixture}/rust/flow-collector-addon" \
  "${fixture}/rust/flow-collector/src" \
  "${fixture}/rust/trapd-addon" \
  "${fixture}/rust/trapd/src" \
  "${fixture}/rust/log-collector-addon" \
  "${fixture}/rust/log-collector/src" \
  "${fixture}/rust/addon-sdk/src/bin" \
  "${fixture}/scripts" \
  "${fixture}/third_party/crate_mirror"
cp "${guard_source}" "${fixture}/scripts/check-native-addon-version-bumps.sh"
chmod +x "${fixture}/scripts/check-native-addon-version-bumps.sh"

cd "${fixture}"
git init -q
git config user.email "native-addon-gate-test@serviceradar.invalid"
git config user.name "ServiceRadar test"

printf 'version: 0.1.0\n' >addons/rdp-adapter/addon.yaml
printf 'version: 0.3.0\n' >addons/anomaly-addon/addon.yaml
printf '[package]\nname = "serviceradar-anomaly-addon"\nversion = "0.3.0"\n' \
  >rust/anomaly-addon/Cargo.toml
printf '[package]\nname = "serviceradar-rdp-adapter"\nversion = "0.1.0"\n' \
  >rust/rdp-adapter/Cargo.toml
printf 'root-lock-v1\n' >Cargo.lock
printf '[package]\nname = "serviceradar-rdp-connector-probe"\nversion = "0.1.0"\n' \
  >rust/rdp-connector-probe/Cargo.toml
printf 'connector-lock-v1\n' >rust/rdp-connector-probe/Cargo.lock
printf 'version: 0.1.0\n' >addons/otel-collector/addon.yaml
printf '[package]\nname = "otel-addon"\nversion = "0.1.0"\n' >rust/otel-addon/Cargo.toml
mkdir -p rust/otel/src
printf 'pub fn collector() {}\n' >rust/otel/src/lib.rs
printf 'version: 0.1.0\n' >addons/gnmi-collector/addon.yaml
printf '[package]\nname = "serviceradar-gnmi-addon"\nversion = "0.1.0"\n' >rust/gnmi-addon/Cargo.toml
printf 'pub fn gnmi_collector() {}\n' >rust/gnmi-collector/src/lib.rs
printf 'version: 0.1.0\n' >addons/bmp-collector/addon.yaml
printf '[package]\nname = "serviceradar-bmp-collector-addon"\nversion = "0.1.0"\n' >rust/bmp-collector-addon/Cargo.toml
printf 'pub fn bmp_collector() {}\n' >rust/bmp-collector/src/lib.rs
printf 'version: 0.1.0\n' >addons/flow-collector/addon.yaml
printf '[package]\nname = "serviceradar-flow-collector-addon"\nversion = "0.1.0"\n' >rust/flow-collector-addon/Cargo.toml
printf 'pub fn flow_collector() {}\n' >rust/flow-collector/src/lib.rs
printf 'version: 0.1.0\n' >addons/trapd/addon.yaml
printf '[package]\nname = "serviceradar-trapd-addon"\nversion = "0.1.0"\n' >rust/trapd-addon/Cargo.toml
printf 'pub fn trapd() {}\n' >rust/trapd/src/lib.rs
printf 'version: 0.1.0\n' >addons/log-collector/addon.yaml
printf '[package]\nname = "serviceradar-log-collector-addon"\nversion = "0.1.0"\n' >rust/log-collector-addon/Cargo.toml
printf 'pub fn log_collector() {}\n' >rust/log-collector/src/lib.rs
printf 'version: 0.1.0\n' >addons/nats-leaf/addon.yaml
printf 'package main\n' >go/cmd/nats-leaf-addon/main.go
cat >MODULE.bazel <<'EOF'
http_archive(
    name = "unrelated_tool",
    sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
    urls = ["https://example.test/unrelated-1.0.tar.gz"],
)

http_archive(
    name = "nats_server_linux_amd64",
    sha256 = "1111111111111111111111111111111111111111111111111111111111111111",
    urls = ["https://example.test/nats-server-v2.14.0-linux-amd64.tar.gz"],
)

http_archive(
    name = "nats_server_linux_arm64",
    sha256 = "2222222222222222222222222222222222222222222222222222222222222222",
    urls = ["https://example.test/nats-server-v2.14.0-linux-arm64.tar.gz"],
)
EOF
printf 'name: bumblebee-scan\nversion: 0.1.0\n' >addons/bumblebee-scan/addon.yaml
printf 'package bumblebee\n' >go/pkg/bumblebee/runner.go
printf 'pub trait Addon {}\n' >rust/addon-sdk/src/lib.rs
printf 'fn main() {}\n' >rust/addon-sdk/src/bin/rust_sample_addon.rs
git add .
git commit -qm "base"
base_commit="$(git rev-parse HEAD)"

# A Rust add-on payload change requires an addon.yaml bump -- and nothing else.
#
# The crate [package] version and the root vendor snapshot are deliberately NOT dragged
# along. This case used to assert the opposite: that the gate failed closed until
# the vendored tree's input index recorded the new Cargo.lock and Cargo.toml hashes. The
# only way to satisfy that was a full re-vendor, which rewrites 625 crate
# directories and discards the Bazel cache for every Rust target -- to restate a version
# string that changes no third-party crate. So the second half asserts the bump passes with
# rust/rdp-adapter/Cargo.toml still at 0.1.0 and the vendor snapshot untouched.
printf 'pub fn adapter_runtime() {}\n' >rust/rdp-adapter/handler.rs
git add .
git commit -qm "change rdp payload without bumping"
expect_failure \
  "rdp native add-on payload changed" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD

printf 'version: 0.1.1\n' >addons/rdp-adapter/addon.yaml
git add addons/rdp-adapter/addon.yaml
git commit -qm "bump rdp add-on manifest only"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The shipped RDP helper resolves its connector/CredSSP graph from the separate
# rdp_connector_crates universe, so that universe's manifest and lockfile are rdp payload
# even though neither lives under rust/rdp-adapter. Changing them alone must still demand a
# manifest bump.
#
# There is deliberately no MODULE.bazel.lock staleness case here any more; see the long note
# in the gate for why that check became unsatisfiable under rules_rs.
# A FRESH BASE, deliberately. The gate compares base..HEAD cumulatively, and rdp's manifest
# already moved 0.1.0 -> 0.1.1 earlier in this fixture; measuring from base_commit would see
# that bump and pass regardless of what this case does.
connector_base="$(git rev-parse HEAD)"
printf '[package]\nname = "serviceradar-rdp-connector-probe"\nversion = "0.1.0"\ndescription = "updated graph"\n' \
  >rust/rdp-connector-probe/Cargo.toml
printf 'connector-lock-v2\n' >rust/rdp-connector-probe/Cargo.lock
git add .
git commit -qm "change connector universe without bumping rdp"
expect_failure \
  "rdp native add-on payload changed" \
  scripts/check-native-addon-version-bumps.sh "${connector_base}" HEAD

printf 'version: 0.1.2\n' >addons/rdp-adapter/addon.yaml
git add addons/rdp-adapter/addon.yaml
git commit -qm "bump rdp for the connector universe change"
scripts/check-native-addon-version-bumps.sh "${connector_base}" HEAD >/dev/null

# Test-only Rust sources do not change the signed add-on runtime payload and
# therefore must not force a fake package-version bump.
printf '#[test]\nfn regression_only() {}\n' >rust/anomaly-addon/src/tests/regression.rs
git add rust/anomaly-addon/src/tests/regression.rs
git commit -qm "add anomaly regression test"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The adjacent production source remains protected by the same version gate.
printf 'pub fn runtime_change() {}\n' >rust/anomaly-addon/src/runtime_change.rs
git add rust/anomaly-addon/src/runtime_change.rs
git commit -qm "change anomaly runtime"
expect_failure \
  "anomaly native add-on payload changed" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
git rm -q rust/anomaly-addon/src/runtime_change.rs
git commit -qm "restore anomaly runtime"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The SDK's sample programs under rust/addon-sdk/src/bin are excluded from the
# library the production add-ons link, so changing one alone needs no bump.
sdk_base="$(git rev-parse HEAD)"
printf 'fn main() { /* changed sample */ }\n' >rust/addon-sdk/src/bin/rust_sample_addon.rs
git add rust/addon-sdk/src/bin/rust_sample_addon.rs
git commit -qm "change the SDK sample program"
scripts/check-native-addon-version-bumps.sh "${sdk_base}" HEAD >/dev/null

# The SDK library itself is compiled into those add-ons and stays payload.
printf 'pub trait Addon { fn changed(&self) {} }\n' >rust/addon-sdk/src/lib.rs
git add rust/addon-sdk/src/lib.rs
git commit -qm "change the SDK library"
expect_failure \
  "anomaly native add-on payload changed" \
  scripts/check-native-addon-version-bumps.sh "${sdk_base}" HEAD
printf 'pub trait Addon {}\n' >rust/addon-sdk/src/lib.rs
git add rust/addon-sdk/src/lib.rs
git commit -qm "restore the SDK library"
scripts/check-native-addon-version-bumps.sh "${sdk_base}" HEAD >/dev/null

# The OTEL add-on binary (and log-collector) include the local otel crate.
printf 'pub fn collector() { /* changed payload */ }\n' >rust/otel/src/lib.rs
git add rust/otel/src/lib.rs
git commit -qm "change shared otel collector payload"
expect_failure \
  "log-collector native add-on payload changed but addons/log-collector/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
printf 'version: 0.1.1\n' >addons/log-collector/addon.yaml
git add addons/log-collector/addon.yaml
git commit -qm "temporarily bump log-collector to verify otel check"
expect_failure \
  "otel-collector native add-on payload changed but addons/otel-collector/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
printf 'pub fn collector() {}\n' >rust/otel/src/lib.rs
printf 'version: 0.1.0\n' >addons/log-collector/addon.yaml
git add rust/otel/src/lib.rs addons/log-collector/addon.yaml
git commit -qm "restore shared otel collector payload"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The gNMI add-on binary includes the local collector crate.
printf 'pub fn gnmi_collector() { /* changed payload */ }\n' >rust/gnmi-collector/src/lib.rs
git add rust/gnmi-collector/src/lib.rs
git commit -qm "change shared gnmi collector payload"
expect_failure \
  "gnmi-collector native add-on payload changed but addons/gnmi-collector/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
printf 'pub fn gnmi_collector() {}\n' >rust/gnmi-collector/src/lib.rs
git add rust/gnmi-collector/src/lib.rs
git commit -qm "restore shared gnmi collector payload"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The BMP add-on binary includes the local collector crate.
printf 'pub fn bmp_collector() { /* changed payload */ }\n' >rust/bmp-collector/src/lib.rs
git add rust/bmp-collector/src/lib.rs
git commit -qm "change shared bmp collector payload"
expect_failure \
  "bmp-collector native add-on payload changed but addons/bmp-collector/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
printf 'pub fn bmp_collector() {}\n' >rust/bmp-collector/src/lib.rs
git add rust/bmp-collector/src/lib.rs
git commit -qm "restore shared bmp collector payload"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The flow-collector add-on binary includes the local collector crate.
printf 'pub fn flow_collector() { /* changed payload */ }\n' >rust/flow-collector/src/lib.rs
git add rust/flow-collector/src/lib.rs
git commit -qm "change shared flow collector payload"
expect_failure \
  "flow-collector native add-on payload changed but addons/flow-collector/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
printf 'pub fn flow_collector() {}\n' >rust/flow-collector/src/lib.rs
git add rust/flow-collector/src/lib.rs
git commit -qm "restore shared flow collector payload"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The trapd add-on binary includes the local trapd library crate.
printf 'pub fn trapd() { /* changed payload */ }\n' >rust/trapd/src/lib.rs
git add rust/trapd/src/lib.rs
git commit -qm "change shared trapd payload"
expect_failure \
  "trapd native add-on payload changed but addons/trapd/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
printf 'pub fn trapd() {}\n' >rust/trapd/src/lib.rs
git add rust/trapd/src/lib.rs
git commit -qm "restore shared trapd payload"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The log-collector add-on binary includes the local collector crate.
printf 'pub fn log_collector() { /* changed payload */ }\n' >rust/log-collector/src/lib.rs
git add rust/log-collector/src/lib.rs
git commit -qm "change shared log collector payload"
expect_failure \
  "log-collector native add-on payload changed but addons/log-collector/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
printf 'pub fn log_collector() {}\n' >rust/log-collector/src/lib.rs
git add rust/log-collector/src/lib.rs
git commit -qm "restore shared log collector payload"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# The Bumblebee add-on binary depends on the shared scanner package, not just
# its command wrapper. Changes there must be versioned as a new signed package.
printf 'package bumblebee\n\nfunc ChangedPayload() {}\n' >go/pkg/bumblebee/runner.go
git add go/pkg/bumblebee/runner.go
git commit -qm "change bumblebee scanner payload"
expect_failure \
  "bumblebee native add-on payload changed but addons/bumblebee-scan/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD

# An unreadable tree object on the path to an existing manifest must fail
# closed rather than look like the add-on is absent at both refs. The tree is
# unchanged between base and head, so git diff never opens it.
corrupt_repo="${fixture}-corrupt"
cp -R "${fixture}" "${corrupt_repo}"
bumblebee_tree="$(git rev-parse "${base_commit}:addons/bumblebee-scan")"
rm -f "${corrupt_repo}/.git/objects/${bumblebee_tree:0:2}/${bumblebee_tree:2}"
(
  cd "${corrupt_repo}"
  expect_failure \
    "failed to inspect ${base_commit}:addons/bumblebee-scan/addon.yaml" \
    scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD
)
rm -rf "${corrupt_repo}"

# A git failure reading the base manifest (for example, a failed promisor fetch
# in a blobless clone or a corrupt object) must fail closed rather than treating
# the existing add-on as newly added.
real_git="$(command -v git)"
mkdir -p "${fixture}/git-shim"
cat >"${fixture}/git-shim/git" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "show" && "\${2:-}" == "${base_commit}:"* ]]; then
  echo "fatal: simulated git show failure for \${2}" >&2
  exit 128
fi
exec "${real_git}" "\$@"
EOF
chmod +x "${fixture}/git-shim/git"
expect_failure \
  "failed to read ${base_commit}:addons/bumblebee-scan/addon.yaml" \
  env PATH="${fixture}/git-shim:${PATH}" \
  scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD

printf 'package bumblebee\n' >go/pkg/bumblebee/runner.go
git add go/pkg/bumblebee/runner.go
git commit -qm "restore bumblebee scanner payload"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# A genuinely new add-on whose manifest does not exist at base_commit must still
# pass when introduced with a valid manifest version at HEAD.
mkdir -p addons/workload-identity rust/workload-identity/src
printf 'version: 0.1.0\n' >addons/workload-identity/addon.yaml
printf 'fn main() {}\n' >rust/workload-identity/src/main.rs
git add addons/workload-identity/addon.yaml rust/workload-identity/src/main.rs
git commit -qm "introduce workload-identity add-on"
scripts/check-native-addon-version-bumps.sh "${base_commit}" HEAD >/dev/null

# Direct JetStream output links both libraries. Start each comparison at the
# last successful bump so it cannot hide the next missing version change.
otel_manifest=addons/otel-collector/addon.yaml
gnmi_manifest=addons/gnmi-collector/addon.yaml
bmp_manifest=addons/bmp-collector/addon.yaml
flow_manifest=addons/flow-collector/addon.yaml
trapd_manifest=addons/trapd/addon.yaml
log_manifest=addons/log-collector/addon.yaml
patch=0
for source in rust/jetstream-push/src/client/engine.rs rust/cert-policy/src/nats_stream.rs; do
  publisher_base="$(git rev-parse HEAD)"
  mkdir -p "$(dirname "${source}")"
  printf 'pub fn publish() {}\n' >"${source}"
  git add "${source}"
  git commit -qm "change OTEL publisher dependency"
  expect_failure \
    "bmp-collector native add-on payload changed but ${bmp_manifest} stayed at 0.1.${patch}" \
    scripts/check-native-addon-version-bumps.sh "${publisher_base}" HEAD
  bmp_next=$((patch + 1))
  printf 'version: 0.1.%s\n' "${bmp_next}" >"${bmp_manifest}"
  git add "${bmp_manifest}"
  git commit -qm "version the updated BMP collector"
  expect_failure \
    "flow-collector native add-on payload changed but ${flow_manifest} stayed at 0.1.${patch}" \
    scripts/check-native-addon-version-bumps.sh "${publisher_base}" HEAD
  flow_next=$((patch + 1))
  printf 'version: 0.1.%s\n' "${flow_next}" >"${flow_manifest}"
  git add "${flow_manifest}"
  git commit -qm "version the updated flow collector"
  if [[ "${source}" == rust/jetstream-push/* ]]; then
    expect_failure \
      "gnmi-collector native add-on payload changed but ${gnmi_manifest} stayed at 0.1.${patch}" \
      scripts/check-native-addon-version-bumps.sh "${publisher_base}" HEAD
    gnmi_next=$((patch + 1))
    printf 'version: 0.1.%s\n' "${gnmi_next}" >"${gnmi_manifest}"
    git add "${gnmi_manifest}"
    git commit -qm "version the updated gNMI collector"
  fi
  expect_failure \
    "log-collector native add-on payload changed but ${log_manifest} stayed at 0.1.${patch}" \
    scripts/check-native-addon-version-bumps.sh "${publisher_base}" HEAD
  log_next=$((patch + 1))
  printf 'version: 0.1.%s\n' "${log_next}" >"${log_manifest}"
  git add "${log_manifest}"
  git commit -qm "version the updated log collector"
  expect_failure \
    "otel-collector native add-on payload changed but ${otel_manifest} stayed at 0.1.${patch}" \
    scripts/check-native-addon-version-bumps.sh "${publisher_base}" HEAD

  patch=$((patch + 1))
  printf 'version: 0.1.%s\n' "${patch}" >"${otel_manifest}"
  git add "${otel_manifest}"
  git commit -qm "version the updated OTEL collector"
  expect_failure \
    "trapd native add-on payload changed but ${trapd_manifest} stayed at 0.1.$((patch - 1))" \
    scripts/check-native-addon-version-bumps.sh "${publisher_base}" HEAD
  printf 'version: 0.1.%s\n' "${patch}" >"${trapd_manifest}"
  git add "${trapd_manifest}"
  git commit -qm "version the updated trapd"
  scripts/check-native-addon-version-bumps.sh "${publisher_base}" HEAD >/dev/null
done

tests_base="$(git rev-parse HEAD)"
mkdir -p rust/jetstream-push/tests rust/jetstream-push/benches
for source in rust/jetstream-push/tests/protocol.rs rust/jetstream-push/benches/publish.rs \
    rust/cert-policy/src/tests.rs rust/cert-policy/src/nats_stream_tests.rs; do
  printf 'fn check() {}\n' >"${source}"
  git add "${source}"
done
git commit -qm "exercise publisher without changing the runtime"
scripts/check-native-addon-version-bumps.sh "${tests_base}" HEAD >/dev/null

# nats-leaf launcher changes and MODULE.bazel nats_server_linux_* updates both
# require bumping addons/nats-leaf/addon.yaml, while unrelated MODULE.bazel
# archives do not.
nats_base="$(git rev-parse HEAD)"
sed -i.bak 's/unrelated-1.0/unrelated-1.1/' MODULE.bazel && rm -f MODULE.bazel.bak
git add MODULE.bazel
git commit -qm "change unrelated MODULE.bazel archive"
scripts/check-native-addon-version-bumps.sh "${nats_base}" HEAD >/dev/null

printf 'package main\n\nfunc changed() {}\n' >go/cmd/nats-leaf-addon/main.go
git add go/cmd/nats-leaf-addon/main.go
git commit -qm "change nats-leaf launcher without bumping"
expect_failure \
  "nats-leaf native add-on payload changed but addons/nats-leaf/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${nats_base}" HEAD
printf 'package main\n' >go/cmd/nats-leaf-addon/main.go
git add go/cmd/nats-leaf-addon/main.go
git commit -qm "restore nats-leaf launcher"
scripts/check-native-addon-version-bumps.sh "${nats_base}" HEAD >/dev/null

sed -i.bak 's/v2\.14\.0-linux-arm64/v2.14.1-linux-arm64/' MODULE.bazel && rm -f MODULE.bazel.bak
git add MODULE.bazel
git commit -qm "bump nats_server_linux_arm64 without bumping nats-leaf manifest"
expect_failure \
  "nats-leaf native add-on payload changed but addons/nats-leaf/addon.yaml stayed at 0.1.0" \
  scripts/check-native-addon-version-bumps.sh "${nats_base}" HEAD

printf 'version: 0.1.1\n' >addons/nats-leaf/addon.yaml
git add addons/nats-leaf/addon.yaml
git commit -qm "bump nats-leaf manifest for nats-server update"
scripts/check-native-addon-version-bumps.sh "${nats_base}" HEAD >/dev/null

echo "native add-on version gate tests passed"
