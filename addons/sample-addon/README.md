# Sample native add-on

Reference native add-on for the agent feature-sets framework (issue #3425). It
exists to prove the `go-plugin` add-on contract end to end — manifest →
signed bundle → control-plane catalog → agent-side supervision — and to serve as
the copy-me starting point for new first-party add-ons.

It is intentionally trivial: it accepts a `message` config field and reports
healthy. The behavior is not the point; the wiring is. It is also the reference
for the data capabilities; see [Data capabilities](#data-capabilities).

## `addons/<id>/` layout convention

A native add-on's **manifest package** lives under `addons/<id>/`:

| File | Purpose |
| --- | --- |
| `addon.yaml` | The add-on manifest (identity, delivery/supervision model, capabilities, requirements, exec, config-schema pointer). Mirrors `plugin.yaml` for WASM plugins. |
| `config.schema.json` | JSON Schema (draft 2020-12) for operator-supplied config. The control plane validates `AddonAssignment.params` against this before persisting. |
| `BUILD.bazel` | Exposes the manifest files (`exports_files` + a `filegroup`) so the signed-bundle build can pull them in. |
| `README.md` | This file — what the add-on is and how it maps onto the framework. |

The add-on's **implementation sources** live next to the rest of the codebase,
not in this directory:

- Go add-ons: `go/cmd/serviceradar-<id>-addon/` (this one: `go/cmd/serviceradar-sample-addon/`).
- Rust add-ons: built against `rust/addon-sdk` (reference: the `rust-sample` add-on, sources in `rust/addon-sdk/src/bin/rust_sample_addon.rs`, manifest in `addons/rust-sample-addon/`).

Keeping the manifest package separate from the source keeps the manifest a small,
reviewable surface and lets the build assemble the per-arch signed bundle from the
compiled binary plus these manifest files.

## Manifest (`addon.yaml`) at a glance

```yaml
id: sample                    # stable add-on id (matches AddonPackage.addon_id)
version: 0.2.0
kind: native
delivery: pushed-artifact     # compiled-in | pushed-artifact | os-package
supervision: agent-sidecar    # config-toggle | agent-sidecar | systemd-service | systemd-timer | ephemeral-helper
language: go                  # go | rust
capabilities:                 # capability ids this add-on advertises
  [sample, record-relay:v1, media-digest-feed:v1, record-return:v1]
requires:
  base_agent: ">=1.2.0"
  platforms: [linux]
  run_as: serviceradar
plugin:
  protocol: grpc              # go-plugin transport
  app_protocol_version: 1
exec:
  binary: serviceradar-sample-addon
  install_path: /usr/local/lib/serviceradar/bin
config_schema: config.schema.json
```

`delivery` + `supervision` are the two axes the agent dispatches on. This sample is
`pushed-artifact` / `agent-sidecar`: a signed per-arch tarball delivered over the
runtime-push rail and supervised by the agent as a `go-plugin` subprocess.

`artifacts[]` (per-arch `object_key` / `sha256` / `signature_ref`) are **not** in
this source manifest — they are populated by the signed-bundle build
(see the `native-addon-builds` capability) and recorded on the `AddonPackage`.

## How it flows through the framework

1. **Build** — `build/native_addons/addon_inventory.bzl` lists this add-on; the
   Bazel rules cross-compile `serviceradar-sample-addon` per `(os, arch)` and
   assemble a deterministic, signed bundle with a `sha256` + `metadata.json`.
2. **Catalog** — an `AddonPackage` (Ash, `staged → approved → revoked`) records the
   manifest, per-arch artifacts, and `config_schema`. An operator approves it,
   optionally narrowing `approved_capabilities`.
3. **Assign** — an `AddonAssignment` targets an agent (uid or cohort) with
   `enabled` + `params`; params are validated against `config.schema.json` before
   persisting.
4. **Deliver** — `AgentConfigGenerator` compiles enabled+approved assignments into
   the typed `AddonAssignmentConfig` section of `AgentConfigResponse`, includes them
   in the `config_version` hash, and the dependency catalog pushes the new config to
   affected agents.
5. **Supervise** — the agent's add-on manager (`go/pkg/agent/addon`) launches the
   `agent-sidecar` as a `go-plugin` client over a Unix-domain socket with AutoMTLS,
   runs health checks with restart backoff + a circuit breaker, and re-launches on a
   binary/args change.
6. **Report** — per-add-on `installed/active/unhealthy` status is reported upward in
   the agent capability status and surfaced per agent.

## Data capabilities

The add-on's sources in `go/cmd/serviceradar-sample-addon/records.go` show the
three data capabilities working together. Every record it relays is a JSON object
with `"schema": "serviceradar.sample_addon_record.v1"` and a `kind`:

| Capability | What the add-on does | Record `kind` |
| --- | --- | --- |
| `record-relay:v1` | Serves its spool over `RelayRecords`. Each call re-sends every record the agent has not acked, with its original `seq`; an ack releases every record up to it. | all of the below |
| `media-digest-feed:v1` | Reads the agent's digest feed and relays one record per frame counting its access units, gaps, the entries those gaps report dropped (at most that many are missing) and session boundaries, then acks the frame. | `media_digests` |
| `record-return:v1` | Answers each return with a record naming its `return_id`, and acks the return only once that record is in the spool. With the spool full it leaves the return unacked, so core keeps it and offers it again. | `return` |
| (config) | With `record_interval_seconds` set, relays a record carrying `message` at that interval, so the relay can be seen working without cameras or consumers. | `heartbeat` |

The full path, with the add-on assigned to an agent:

1. The agent appends each relayed record to its edge spool as a
   `serviceradar.addon.record` v1 record; core publishes the payload unchanged on
   `addons.records.sample.v1` in `ADDON_RECORDS`, with the headers `Sr-Agent-Id`,
   `Sr-Addon-Id`, `Sr-Addon-Version` and `Sr-Addon-Instance`.
2. A consumer listed under `addonRecords.consumers` in the chart, with
   `addons: [sample]`, reads those records through its own pull consumer.
3. With `returns: true` on that entry, the consumer answers a record by
   publishing on `addons.returns.sample.v1` with the record's `Sr-Agent-Id` and
   `Sr-Addon-Instance` headers and its own `Nats-Msg-Id`.
4. Core delivers the return to that instance on that agent; the add-on relays a
   `return` record naming the `Nats-Msg-Id`, which the consumer sees on
   `addons.records.sample.v1`.

The spool here is in memory, and `seq` starts from the clock so it still
increases across a restart. A real add-on keeps its spool and next `seq` on disk,
so records it has not relayed survive a restart.

## Authoring a new add-on

See the operator/author overview and the **author checklist** in
[`docs/docs/native-addons.md`](../../docs/docs/native-addons.md). The short version:
copy this directory to `addons/<your-id>/`, write your manifest + schema, implement
the add-on service against the Go SDK (`go/pkg/addon`) using the gRPC contract in
`proto/agent/addon/v1/`, and add an inventory entry so the release build picks it up.
