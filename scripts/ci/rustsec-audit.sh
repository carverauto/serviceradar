#!/usr/bin/env bash
# RustSec audit of every Cargo.lock in the repository.
#
# usage: scripts/ci/rustsec-audit.sh <advisory-db-dir>
#
# Fails on any RustSec vulnerability, any warning (unmaintained, unsound, yanked) that is
# not listed in ignores_for() below, and on any lockfile whose yanked check could not run.
#
# Why this exists. The previous CI step audited only rust/rdp-connector-probe/Cargo.lock,
# so advisories against the root workspace and the other standalone crates accumulated
# unseen. It also passed --no-fetch, and cargo-audit couples the crates.io index refresh
# to the advisory-db fetch: with --no-fetch it only reads the local index cache, which is
# empty on a fresh runner, so every package logged "couldn't check if the package is
# yanked" as a non-fatal message and the yanked check silently never ran.
#
# This script therefore:
#   * discovers lockfiles with `git ls-files`, so a new standalone crate is audited
#     without anyone editing this file;
#   * lets cargo-audit fetch (advisory db into <advisory-db-dir>, and the crates.io
#     sparse index entries it needs for the yanked check);
#   * treats a yanked check that could not run as a failure, not as a pass.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <advisory-db-dir>" >&2
  exit 2
fi
advisory_db="$1"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPO_ROOT}"

if ! command -v cargo-audit >/dev/null 2>&1; then
  echo "cargo-audit is not on PATH; refusing to report an audit that did not run" >&2
  exit 1
fi

# Accepted advisories, per lockfile. Every entry needs a reason a reviewer can check:
# what pulls the crate in, and why the advisory is not reachable or has no fix. Remove an
# entry when its crate leaves the lockfile or a fixed version becomes available.
ignores_for() {
  case "$1" in
    Cargo.lock)
      # rkyv 0.7.46: optional dependency of rust_decimal whose `rkyv` feature nothing
      #   enables; `cargo tree --target all -e all -i rkyv` prints nothing, so it is never
      #   compiled. The fix is only in rkyv 0.8.
      echo RUSTSEC-2026-0235
      # rsa 0.9.10 (Marvin timing side channel): no fixed release exists. Reached only
      #   through zen-engine -> reqsign, the cloud request-signing used by zen function
      #   nodes' HTTP auth providers.
      echo RUSTSEC-2023-0071
      # time 0.3.46: the fix (0.3.47) cannot be taken. async-nats' blanket
      #   `impl<Kind> From<Kind> for Error<Kind>` fails to compile (E0119) against
      #   time >= 0.3.47, which is why the root Cargo.toml caps time below 0.3.47. The
      #   advisory covers parsing with the Rfc2822 well-known format only; no first-party
      #   code parses RFC 2822, and the in-graph dependents only format it.
      echo RUSTSEC-2026-0009
      # rustls-pemfile (unmaintained): a direct dependency; replacing it with the
      #   rustls-pki-types PEM API is a source change tracked separately.
      echo RUSTSEC-2025-0134
      # smartstring (unmaintained): swc_ecma_parser inside zen-engine.
      echo RUSTSEC-2026-0249
      # diesel-async 0.7.4 (unsound): the defect is in the MySQL backend's date/time
      #   handling; srql enables only the `postgres` backend. The fix is 0.9.0, a
      #   breaking upgrade of srql's database layer tracked separately.
      echo RUSTSEC-2026-0138
      # chrono 0.4.45 (unmaintained since 2026-09-14; no vulnerability reported, no
      #   patched release): eight first-party crates use it directly, and diesel,
      #   postgres-types, arrow-array, bgpkit-parser, procfs and zen-expression require
      #   it, so first-party code alone cannot drop it from the lock.
      #   https://rustsec.org/advisories/RUSTSEC-2026-0543 . Accepted 2026-11-17; review
      #   by 2027-02-17, and sooner if a vulnerability is reported against it.
      echo RUSTSEC-2026-0543
      # chrono-tz 0.10.4 (unmaintained, same notice as chrono): serviceradar-flowgger and
      #   zen-expression use it for zone lookups. It leaves with chrono.
      #   https://rustsec.org/advisories/RUSTSEC-2026-0555 . Accepted 2026-11-17; review
      #   by 2027-02-17.
      echo RUSTSEC-2026-0555
      # humantime 2.4.0 (unmaintained; no vulnerability reported): only zen-expression
      #   requires it, through zen-engine's latest release (2.1.8).
      #   https://rustsec.org/advisories/RUSTSEC-2026-0542 . Accepted 2026-11-17; review
      #   by 2027-02-17, and remove once a zen-engine release drops it.
      echo RUSTSEC-2026-0542
      # curve25519-dalek 4.1.3 (AVX-512 backend scalar-multiplication bug, patched only
      #   in >= 5.1.0): async-nats 0.53 -> nkeys 0.4.5 -> ed25519-dalek 2.2.0 ->
      #   curve25519-dalek 4.1.3. No fixed 4.x exists, nkeys 0.4.5 is the latest release
      #   and requires ed25519-dalek ^2, and ed25519-dalek 2 requires curve25519-dalek ^4.
      #   For 4.0.0..4.1.3 the advisory applies only when the crate is compiled with a
      #   nightly rustc (its build.rs then enables runtime AVX-512 selection). Every build
      #   of the crates that link it uses stable 1.98.0: Bazel's rules_rust toolchain
      #   (MODULE.bazel RUST_DEFAULT_VERSION), rust-toolchain.toml for cargo, and every
      #   Dockerfile that builds a workspace crate (rust:1.98.0 images, or rustup 1.98.0 in
      #   the Elixir and RPM builders). A new Dockerfile or CI job that builds a workspace
      #   crate on nightly invalidates this entry.
      #   The 5.x copy in this lock (via edge-onboarding) is already on 5.1.0.
      #   https://rustsec.org/advisories/RUSTSEC-2026-0620 . Accepted 2026-11-29; review
      #   by 2027-02-28, and remove when nkeys moves to ed25519-dalek 3.
      echo RUSTSEC-2026-0620
      # rquickjs-sys 0.10.0 (bundled QuickJS-ng: use-after-free and overflow bugs reachable
      #   from ordinary JavaScript, patched only in >= 0.15.0): zen-engine 2.1.8, its latest
      #   release, requires rquickjs ^0.10, and serviceradar-zen-normalize uses it to run
      #   log rules. This IS reachable: a log rule can contain a JavaScript function node, so
      #   whoever can write or import a rule can run script in that engine. Accepted only
      #   because no fixed zen-engine release exists. topology-atlas, the other user, is on
      #   0.15.0; do not add another crate on an older rquickjs, since this entry covers
      #   the whole lockfile.
      #   https://rustsec.org/advisories/RUSTSEC-2026-0709 . Accepted 2026-12-22; review
      #   by 2027-01-22, and remove once a zen-engine release takes rquickjs >= 0.15.
      echo RUSTSEC-2026-0709
      ;;
    rust/netprobe/ebpf/Cargo.lock)
      # anyhow 1.0.102 (unsound downcast_mut after context): only aya-build, the host
      #   build script of aya-ebpf, uses it; it is not in the shipped eBPF object. The
      #   fix means re-vendoring third_party/netprobe_ebpf_vendor, which is tied to the
      #   pinned nightly (see that directory's README).
      echo RUSTSEC-2026-0190
      # serde_json 1.0.150 (RawValue validation skip / untrusted Value stack overflow,
      #   patched in >= 1.0.157; bool map-key non-UTF-8 error message, patched in
      #   >= 1.0.156): reached solely via aya-build -> cargo_metadata, the host build
      #   script of aya-ebpf-bindings/aya-ebpf-cty; it is not compiled into the shipped
      #   no_std eBPF object and only parses local cargo metadata at build time.
      #   Upgrading requires re-vendoring third_party/netprobe_ebpf_vendor against the
      #   pinned nightly (see that directory's README).
      #   https://rustsec.org/advisories/RUSTSEC-2026-0649
      #   https://rustsec.org/advisories/RUSTSEC-2026-0650
      #   https://rustsec.org/advisories/RUSTSEC-2026-0659
      #   Accepted 2026-12-07 (0649/0650) and 2026-12-08 (0659); review by 2027-03-07,
      #   and remove on the next third_party/netprobe_ebpf_vendor refresh.
      echo RUSTSEC-2026-0649
      echo RUSTSEC-2026-0650
      echo RUSTSEC-2026-0659
      ;;
    rust/rdp-connector-probe/Cargo.lock)
      # Reviewed IronRDP family: blocking/connector 0.10.0, core 0.2.1, graphics/pdu
      # 0.9.0, session 0.11.0.
      # rsa Marvin timing issue via connector 0.10.0 -> sspi 0.21.1 -> picky
      #   7.0.0-rc.25; no fixed upgrade is available in this IronRDP family.
      echo RUSTSEC-2023-0071
      # atomic-polyfill is unmaintained, in connector 0.10.0's forced sspi/scard build
      #   subtree; ServiceRadar rejects smart-card redirection at runtime.
      echo RUSTSEC-2023-0089
      # pin-utils 0.1.0 (unmaintained; upstream archived 2026-10-01, no patched release):
      #   connector 0.10.0 -> sspi 0.21.1 -> async-dnssd 0.5.1, a dependency sspi declares
      #   only for cfg(any(target_os = "macos", target_os = "ios")). Every async-dnssd
      #   release since 0.5.0 requires pin-utils, and every sspi release through 0.23.1
      #   requires async-dnssd ^0.5, so no upgrade in this family drops it. The advisory
      #   reports no vulnerability; pin-utils is a macro-only crate (pin_mut!).
      #   https://rustsec.org/advisories/RUSTSEC-2026-0441 . Accepted 2026-11-06; review
      #   by 2027-02-01, and remove once an async-dnssd release drops pin-utils.
      echo RUSTSEC-2026-0441
      # heapless 0.7.17 (unsoundness advisories published 2026-11-18, patched only in
      #   heapless >= 0.8/0.9): reached solely via connector 0.10.0 -> sspi 0.21.1 ->
      #   winscard 0.3.3 -> iso7816 0.1.4 -> heapless 0.7.17, the same forced sspi/scard
      #   build subtree as atomic-polyfill above. ServiceRadar rejects smart-card
      #   redirection at runtime, and iso7816 0.1.4 pins heapless ^0.7.
      #   https://rustsec.org/advisories/RUSTSEC-2026-0574 .. RUSTSEC-2026-0582 .
      #   Accepted 2026-11-19; review by 2027-02-19, and remove once ironrdp-connector
      #   drops the forced sspi/scard dependency or upgrades iso7816 off heapless 0.7.
      echo RUSTSEC-2026-0574
      echo RUSTSEC-2026-0575
      echo RUSTSEC-2026-0576
      echo RUSTSEC-2026-0577
      echo RUSTSEC-2026-0578
      echo RUSTSEC-2026-0579
      echo RUSTSEC-2026-0580
      echo RUSTSEC-2026-0581
      echo RUSTSEC-2026-0582
      # curve25519-dalek 5.0.0-rc.1 (AVX-512 backend scalar-multiplication bug, patched
      #   in >= 5.1.0): connector 0.10.0 -> picky 7.0.0-rc.25 and sspi 0.21.1 both pin
      #   curve25519-dalek =5.0.0-rc.1 (ed25519-dalek and x25519-dalek =3.0.0-rc.1), so it
      #   cannot move to 5.1.0 in this IronRDP family. For 4.2.0..5.0.0-rc.1 the advisory
      #   applies only when the crate is compiled with
      #   --cfg curve25519_dalek_backend="unstable_avx512" on nightly. The probe does
      #   not set that flag and builds with the stable
      #   rules_rust toolchain (MODULE.bazel RUST_DEFAULT_VERSION) and rust-toolchain.toml.
      #   https://rustsec.org/advisories/RUSTSEC-2026-0620 . Accepted 2026-11-29; review
      #   by 2027-02-28, and remove once the IronRDP family moves off picky 7.0.0-rc.25 and
      #   sspi 0.21 (ironrdp-connector >= 0.11 requires picky 7.0.0-rc.26, which takes
      #   ed25519-dalek ^3).
      echo RUSTSEC-2026-0620
      ;;
  esac
}

# A directory holding .cargo-checksum.json is a `cargo vendor` copy of a dependency's
# source. Cargo never resolves a dependency's own Cargo.lock, so those lockfiles describe
# nothing that is built; third_party/netprobe_ebpf_vendor/ carries dozens of them.
lockfiles=()
skipped=0
while IFS= read -r lockfile; do
  if [[ -f "$(dirname "${lockfile}")/.cargo-checksum.json" ]]; then
    skipped=$((skipped + 1))
    continue
  fi
  lockfiles+=("${lockfile}")
done < <(git ls-files -- '*Cargo.lock')

if [[ ${#lockfiles[@]} -eq 0 ]]; then
  echo "no Cargo.lock files found; refusing to report an audit of nothing" >&2
  exit 1
fi

echo "auditing ${#lockfiles[@]} lockfile(s); skipping ${skipped} vendored-dependency lockfile(s)"

summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
{
  echo "## RustSec audit"
  echo
  echo "| Lockfile | Result | Accepted advisories |"
  echo "| --- | --- | --- |"
} >> "${summary}"

log="$(mktemp)"
trap 'rm -f "${log}"' EXIT

index_attempts=4
failed=()
for lockfile in "${lockfiles[@]}"; do
  args=()
  ignored=()
  while IFS= read -r id; do
    [[ -n "${id}" ]] || continue
    args+=(--ignore "${id}")
    ignored+=("${id}")
  done < <(ignores_for "${lockfile}")

  # A cold crates.io index makes some yanked-check lookups time out. Entries that did
  # arrive stay cached in CARGO_HOME, so a retry only refetches the ones that failed.
  for attempt in $(seq 1 "${index_attempts}"); do
    echo
    echo "=== ${lockfile} (attempt ${attempt}/${index_attempts})"
    status=0
    cargo audit --db "${advisory_db}" --file "${lockfile}" --deny warnings \
      ${args[@]+"${args[@]}"} > "${log}" 2>&1 || status=$?
    cat "${log}"

    result="pass"
    if [[ ${status} -ne 0 ]]; then
      result="FAIL (cargo audit exit ${status})"
    fi
    # cargo-audit reports an index it could not read as a message, not as a failure, and
    # carries on: the yanked check then silently covers nothing.
    if grep -Eq "couldn't (check if the package is yanked|update crates.io index)" "${log}"; then
      result="FAIL (yanked check could not run)"
      continue
    fi
    break
  done
  if [[ "${result}" != "pass" ]]; then
    failed+=("${lockfile}: ${result}")
  fi

  echo "| \`${lockfile}\` | ${result} | ${ignored[*]:-none} |" >> "${summary}"
done

if [[ -d "${advisory_db}/.git" ]]; then
  echo
  echo "advisory-db: $(git -C "${advisory_db}" log -1 --format='%H %cI')"
  echo >> "${summary}"
  echo "advisory-db commit: \`$(git -C "${advisory_db}" log -1 --format='%H')\`" >> "${summary}"
fi

if [[ ${#failed[@]} -ne 0 ]]; then
  echo
  echo "RustSec audit failed:" >&2
  printf '  %s\n' "${failed[@]}" >&2
  exit 1
fi

echo
echo "RustSec audit passed for ${#lockfiles[@]} lockfile(s)"
