# Proposed gNMIc parity inventory

The compatibility target covers every feature of [gNMIc v0.50.0](https://github.com/openconfig/gnmic/tree/v0.50.0).
All entries are proposed work. Paths below are relative to that release unless marked otherwise.
Use the executable command tree, registrations and handlers to resolve differences with `docs/cmd` and `docs/user_guide`.
Track every flag, alias, default, config field, environment binding, protocol option and error case under its family.
No separate enterprise or experimental feature switch was found in the release command registrations.

## Commands and developer tools

Source pointers include `pkg/cmd/root.go`, `pkg/cmd/`, `pkg/app/`, `pkg/api/` and `docs/global_flags.md`.

- Cover global and command help, aliases, argument validation, exit status, stdout and stderr, request printing, target prefixes and quiet mode.
- Cover `completion` for Bash, Zsh and Fish, `tree` with flat and detailed output, `version` and `version upgrade` using a binary or package.
- Cover interactive `prompt`, command and YANG suggestions, colors, target and subscription list/show, output list, polling and quit.
- Cover `path` browsing and `generate` from YANG files, search directories and module exclusions. Include nested configuration, JSON, path selection and naming conventions.
- Cover `generate path` with XPath and gNMI forms, prefixes, search, types, descriptions, config/state filters and non-leaves. Cover `generate set-request` for updates and replacements.
- Cover `diff` between reference and comparison targets using Get or Subscribe. Include `diff setrequest` and `diff set-to-notifs` on textproto files, full output and differences only.
- Cover `processor` with delimited event arrays, ordered processor selection, JSON output and Prometheus previews. Check its `remote_write` spelling against the sink key `prometheus_write`.
- Cover `collect` and the targets, subscriptions, inputs, outputs and processors subcommands, list/get/set/delete verbs, response formats and detail views. In `pkg/cmd/collector/processors.go` set/delete are stubs. Exercise mutations through the API and track the CLI gap separately.
- Provide Rust equivalents of the public client, target/session lifecycle, path parser, request and response builders, server handlers, tunnel and utility APIs. Include custom encoding numbers, aggregation, extensions and cancellation.

## RPCs, wire data and presentation

Cross-check `pkg/api/gnmi_msgs.go`, `pkg/api/target/`, `pkg/config/`, `pkg/app/const.go` and `pkg/formatters/formats.go`.

- `capabilities` covers protocol version, models, encodings and extensions. Exercise concurrent targets, partial failures and capability checks before starting streams.
- `get` covers ALL, CONFIG, STATE and OPERATIONAL, multiple paths, model filters, depth, values only, processors and dry runs.
- `set` covers delete, update, replace, union-replace, typed and inferred values, delimiters, trimming, path/value pairs, files, CLI-origin text, request templates and variables, protobuf requests, dry runs and per-operation results.
- Cover commit IDs, confirmed commits, rollback duration, confirmation and cancellation. Cover conditional `getset` with expressions and templated update, replace and delete operations.
- `subscribe` covers inline and named lists, ONCE, POLL with repeated requests, STREAM with TARGET_DEFINED, ON_CHANGE, SAMPLE and mixed per-path subscriptions.
- Include subscription routing, set-target, model filters, QoS, updates-only, depth, history snapshot and range, sample and heartbeat intervals, redundant suppression, initial state, sync, cancellation, retry, backoff, lock retry and config watching.
- Preserve prefix, origin, target, escaped keys, wildcards, legacy paths and values, nanosecond timestamps, duplicates, updates, deletes, sync and errors. Retain valid members of malformed non-atomic responses and reject malformed atomic groups together.
- Cover JSON, JSON_IETF, BYTES, ASCII and PROTO. Exercise every TypedValue alternative including signed and unsigned limits, decimal, float, double, leaf lists, Any and protobuf bytes.
- Cover proto files and import directories, dynamic descriptors, registered extension IDs, additional request extensions and response decoding. See `pkg/config/gnmi_ext.go` and `pkg/utils/gnmiext.go`.
- Compare `json`, `protojson`, `prototext`, `proto`, `event` and `flat` rendering, ordering, indentation, timestamps, latency and metadata. Keep native telemetry binary through JetStream.

## Configuration and sessions

Use `pkg/app/app.go`, `pkg/config/config.go`, `pkg/file/file.go`, `pkg/api/types/` and `pkg/api/target/target.go`.

- Cover file discovery and explicit config, YAML, JSON, TOML, environment expansion and precedence, global and local flags, named resources and per-target overrides. Check local files, stdin, HTTP(S), FTP and SFTP where accepted. Test documented HCL and Properties inputs separately against the pinned reader.
- Cover address lists, ports, target files, tags, event tags, metadata, per-target subscriptions and outputs, proxy environment settings, SOCKS5, Unix sockets and TCP.
- Cover username/password metadata, auth schemes, static tokens, TLS trust roots, mTLS, client authentication, server name, certificate reload on reconnect, version bounds, exact versions and cipher suites.
- Track plaintext, verification bypass, TLS key logging and API secret exposure as explicit compatibility cases. Require governed handling and test redaction and access denial with synthetic credentials.
- Cover timeouts, gzip, message and buffer limits, HTTP/2 stream and connection windows, adaptive and static settings, read/write buffers, TCP and gRPC keepalive and idle-stream policy.

## Registered integrations

Use each `pkg/<family>/all/all.go` import list and its registration keys. Compare each adapter's configuration, defaults, templates, metadata, batching, buffering, worker counts, rate limits, authentication, delivery, errors and shutdown where applicable.

- Inputs in `pkg/inputs` (3) include `kafka`, `nats` and `jetstream`. Test subjects, topics, groups, durable consumers, acknowledgements, replay, decoding and forwarding.
- Outputs in `pkg/outputs` (14) include `asciigraph`, `file`, `tcp`, `udp`, `kafka`, `nats`, `jetstream`, `gnmi`, `influxdb`, `clickhouse`, `otlp`, `prometheus`, `prometheus_write` and `snmp`.
- Check files and standard streams, rotation, network framing, topic and subject templates, database mapping, OTLP over HTTP and gRPC, Prometheus scraping and remote write, SNMP traps and informs, and the separate gNMI output server.
- Exercise JetStream stream creation, storage and retention, subject selection, publish acknowledgements and reconnects. Include incompatible format checks such as binary `proto` on the `file` output.
- Track the legacy STAN input and output separately. Both have guide pages in `docs/user_guide` and neither appears in the release registries.
- Loaders in `pkg/loaders` (4) include `consul`, `docker`, `file` and `http`. Cover discovery, filtering, polling and watches, templates, add/delete hooks, expiry and reconciliation.
- Lockers in `pkg/lockers` (3) include `consul`, `k8s` and `redis`. Cover service registration, discovery, lock ownership, renewals, timeouts, release, failure recovery and Kubernetes client QPS and burst controls.
- Actions in `pkg/actions` (4) include `gnmi`, `http`, `script` and `template`. Test trigger conditions, action chains, context, variables, results, timeouts and failures. Include Get, Set variants and Subscribe actions.

### Event processing

The 25 built-in keys come from `pkg/formatters/all/all.go`. Exercise each independently and in ordered chains, including conditions, state, isolation between outputs and processor failures.

- Selection and routing include `event-allow`, `event-drop`, `event-keep`, `event-delete`, `event-rate-limit`, `event-trigger` and `event-write`.
- Tags and fields include `event-add-tag`, `event-extract-tags`, `event-to-tag`, `event-value-tag`, `event-value-tag-v2` and `event-strings`. The v2 key is registered despite lacking a separate guide page.
- Conversion includes `event-convert`, `event-data-convert`, `event-date-string`, `event-duration-convert`, `event-ieeefloat32`, `event-override-ts` and `event-time-epoch`.
- Composition and evaluation include `event-combine`, `event-group-by`, `event-merge`, `event-jq` and `event-starlark`.
- Cover template functions, conditions and pipelines in `pkg/gtemplate`, `pkg/formatters` and `pkg/pipeline`. The documented `event-plugin` facility registers external executables by basename. Test discovery, glob, handshake, RPC, startup timeout and cleanup against `pkg/formatters/plugin_manager/manager.go`.

## Servers, caching and high availability

- `listen` accepts Nokia SR OS dial-out Publish streams. Cover TLS, limits, sync, `Nokia.SROS.root` descriptor decoding, metrics and output fan-out in `pkg/cmd/listener/listener.go`.
- Cover reverse gRPC tunnel registration, TLS, target ID and type matching, wait time, disconnect and rediscovery. Compare startup and dynamic target matches in `pkg/config/tunnel_server.go`, `pkg/app/tunnel.go` and `pkg/collector/managers/targets`.
- `proxy` forwards live Get, Set and Subscribe to selected targets. Check ONCE and STREAM fan-out, target rewriting, sync, errors and cancellation. POLL returns Unimplemented in `pkg/app/proxy.go`.
- Cover the `subscribe` and `collect` gNMI servers in `pkg/gnmiserver` and `pkg/collector/api/gnmi`. Check Capabilities, cached Get and Subscribe, internal `gnmic` origin, target selection and relayed Set with read-only defaults.
- Despite the Get relay description in `docs/user_guide/collector/collector_intro.md`, ordinary Get reads cache in `pkg/gnmiserver/unary.go`. The separate `pkg/outputs/gnmi_output` server relays Get and Set and serves subscriptions from its cache.
- Check TLS, Consul service registration, timeouts, rate and concurrency limits, message sizes, sample and heartbeat minima, target isolation and overload responses in `pkg/config/gnmi_server.go`.
- Cache types in `pkg/cache/cache.go` are `oc`, `nats`, `jetstream` and `redis`. Compare local and distributed reads, updates, deletes, eviction, replay, wildcard queries, empty results, timestamp overrides, ONCE, POLL and both sampled and change-driven streams.
- Cover clustered and standalone operation, service watches, leader election, tag affinity, assignments, balancing, drain, failover and orphan recovery in `pkg/app/clustering.go` and `pkg/collector/managers/cluster`. Assert single ownership after convergence.

## Control plane and operations

- Compare both HTTP surfaces under `/api/v1`. In `pkg/app/routes.go` cover configuration views, target mutations, subscription binding, runtime target start/stop, cluster members, leadership, drain, rebalance, health and shutdown.
- In `pkg/collector/api/server/routes.go` cover configuration CRUD for targets, subscriptions, processors, inputs, outputs and tunnel target matches. Include binding patches, target state, runtime views, assignments, cluster move, leadership, drain, rebalance, health and shutdown.
- Check full replacement and reset, omitted resource deletion, gzip and validation in `apply.go`. Check initial SSE snapshots and create/update/delete streams for every kind and config/state filter in `sse.go`. Test IDs with escaped separators and single decoding.
- In `pkg/collector/store` and `pkg/collector/managers` verify intended and observed state, startup failure reasons, retries with jitter, replacement, disable, removal and reassignment during retry, stream cancellation races, lock release and metric cleanup.
- Cover structured and text logging, rotation, compression, health log controls, Prometheus metrics, profiling, pprof, Pyroscope and graceful shutdown in `pkg/app`, `pkg/config/api_server.go` and `pkg/collector/collector.go`.
- Cover installation, upgrades and distribution for Linux, macOS, Windows and containers. Check single-instance, clustered and pipeline topologies from `docs/install.md` and `docs/deployments` across Compose, containerlab and Kubernetes as applicable.

## Evidence required for closure

Run paired synthetic scenarios against the pinned release and Rust implementation. Record source path, feature, arguments, effective config, expected and observed results, negative cases and reproducible evidence for every row.
Compare RPC traces, decoded values, event and byte output, API status and stream order, persisted messages and recovery after faults. Test adapters against independent peers.
Keep every discrepancy open until demonstrated or explicitly resolved. ServiceRadar integrations must retain unified credentials, authenticated APIs, RBAC, auditing and JetStream-first storage. Track any policy conflict explicitly.

## Post-release comparison

The separate benchmark source at `31d3bbda00adf6b54c5336f2c836484addb798ed` has unchanged integration import lists.
Its `docs/changelog.md` adds subscription `--config-only`, ConfigSubscriptionSyncDone boundaries, event and flat extensions, extension-only descriptors, Kafka output default 2.5.0, cache concurrency fixes and configurable watch buffering with latest-per-object recovery for slow watchers and SSE.
Track stronger apply validation, cluster metrics, Kubernetes lease management and output limiter changes in `pkg/collector/api/server/apply_validation.go`, `pkg/collector/managers/cluster/metrics.go`, `pkg/lockers/k8s_locker` and `pkg/outputs/limiter.go` separately.

## Distribution and documentation

Compare the reference release assets and build matrix in `.goreleaser.yml`.
Test installation, reproducible static linking where supported, version,
upgrade, uninstall, package metadata, archive checksums, container startup
and an offline help session on each platform. Verify the quick start,
command reference, YANG examples, collector configurations, troubleshooting
and migration guide against real binaries with deterministic synthetic peers.
