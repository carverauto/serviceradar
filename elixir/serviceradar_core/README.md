# ServiceRadar Core

Core business logic library for the ServiceRadar distributed monitoring platform.

## Overview

`serviceradar_core` is a shared Elixir library that contains:

- **Ash Domains**: Identity, Inventory, Infrastructure, Monitoring, Edge
- **Cluster Management**: libcluster + Horde for distributed process management
- **mTLS Integration**: X.509 certificate helpers for secure cluster communication
- **Telemetry**: Shared metrics and event definitions

This library is used as a dependency by:
- `serviceradar_web` (Phoenix web application)
- `serviceradar_gateway` (Standalone edge gateway)

Note: Monitoring agents are now Go-based (`serviceradar-agent`) and communicate via gRPC,
not ERTS distribution. The AgentRegistry is still used to track connected agents.

## Installation

Add `serviceradar_core` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:serviceradar_core, path: "../elixir/serviceradar_core"}
    # or for published hex package:
    # {:serviceradar_core, "~> 0.1.0"}
  ]
end
```

## Configuration

### Database

```elixir
config :serviceradar_core, ServiceRadar.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "serviceradar_dev",
  pool_size: 10
```

### Cluster

```elixir
config :serviceradar_core,
  cluster_enabled: true

config :libcluster,
  topologies: [
    serviceradar: [
      strategy: Cluster.Strategy.Epmd,
      config: [hosts: [:"web@host1", :"gateway@host2"]]
    ]
  ]
```

### SPIFFE/mTLS

```elixir
config :serviceradar_core, :spiffe,
  trust_domain: "serviceradar.local",
  cert_dir: "/etc/serviceradar/certs",
  mode: :filesystem
```

### Oban (Background Jobs)

```elixir
config :serviceradar_core, Oban,
  repo: ServiceRadar.Repo,
  queues: [default: 10, alerts: 5, sweeps: 20, edge: 10],
  plugins: [{Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7}]
```

## Ash Domains

### Identity

User management, authentication, and API tokens.

```elixir
# Create a user
ServiceRadar.Identity.User
|> Ash.Changeset.for_create(:create, %{email: "user@example.com", password: "secret"})
|> Ash.create!()
```

### Inventory

Partition and service inventory management.

### Infrastructure

Devices, gateways, and agents.

### Monitoring

Alerts, logs, and observability data.

### Edge

Edge onboarding, packages, and deployment.

## Cluster & Registry

### Gateway Registration

```elixir
# Register a gateway in the distributed registry
ServiceRadar.GatewayRegistry.register(%{
  partition_id: "partition-1",
  gateway_id: "gateway-001",
  domain: "example.com",
  capabilities: [:icmp, :tcp, :http]
})

# Find gateways for a partition
ServiceRadar.GatewayRegistry.find_by_partition("partition-1")
```

### Agent Registration

Agents are registered when they connect via gRPC. The gateway handles registration:

```elixir
# When a Go agent connects via gRPC, the gateway registers it:
ServiceRadar.AgentRegistry.register(%{
  partition_id: "partition-1",
  gateway_id: "gateway-001",
  agent_id: "agent-001",
  capabilities: [:snmp, :wmi]
})
```

## SPIFFE Integration

```elixir
# Get SSL options for ERTS distribution
{:ok, ssl_opts} = ServiceRadar.SPIFFE.ssl_dist_opts()

# Build a SPIFFE ID
spiffe_id = ServiceRadar.SPIFFE.build_spiffe_id(:gateway, "partition-1", "gateway-001")
# => "spiffe://serviceradar.local/gateway/partition-1/gateway-001"

# Verify a peer's SPIFFE ID
{:ok, verified_id} = ServiceRadar.SPIFFE.verify_peer_id(peer_cert)
```

## Telemetry

```elixir
# Emit events
ServiceRadar.Telemetry.emit_cluster_event(:node_connected, %{node: :"gateway@host1"})
ServiceRadar.Telemetry.emit_gateway_event(:registered, %{partition_id: "p1", gateway_id: "gateway-001"})

# Get metrics definitions for Phoenix.LiveDashboard
metrics = ServiceRadar.Telemetry.metrics()

# Attach default handlers for logging
ServiceRadar.Telemetry.attach_default_handlers()
```

## Standalone Release Configuration

For standalone gateway releases, configure the cluster to join the main ServiceRadar cluster.
Note: Agents are now Go-based and do not join the ERTS cluster - they connect via gRPC:

```elixir
# rel/env.sh.eex
export RELEASE_DISTRIBUTION=name
export RELEASE_NODE=gateway@${HOSTNAME}

# Enable TLS distribution
export ERL_FLAGS="-proto_dist inet_tls -ssl_dist_optfile /etc/serviceradar/ssl_dist.conf"
```

### ssl_dist.conf

```erlang
[{server, [
  {certfile, "/etc/serviceradar/certs/svid.pem"},
  {keyfile, "/etc/serviceradar/certs/svid-key.pem"},
  {cacertfile, "/etc/serviceradar/certs/bundle.pem"},
  {verify, verify_peer},
  {fail_if_no_peer_cert, true}
]},
{client, [
  {certfile, "/etc/serviceradar/certs/svid.pem"},
  {keyfile, "/etc/serviceradar/certs/svid-key.pem"},
  {cacertfile, "/etc/serviceradar/certs/bundle.pem"},
  {verify, verify_peer}
]}].
```

## Migration from web-ng

The `web-ng` application has been refactored to use `serviceradar_core` as a shared library. Here's what changed:

### Repo Migration

The database repository has been moved from `ServiceRadarWebNG.Repo` to `ServiceRadar.Repo` in `serviceradar_core`. The old `ServiceRadarWebNG.Repo` module now delegates to `ServiceRadar.Repo` for backwards compatibility.

```elixir
# Old way (still works via delegation)
alias ServiceRadarWebNG.Repo
Repo.all(User)

# New way (preferred)
alias ServiceRadar.Repo
Repo.all(User)
```

### Configuration Changes

Database configuration should now use `:serviceradar_core`:

```elixir
# config/dev.exs
config :serviceradar_core, ServiceRadar.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "serviceradar_dev"
```

### Docker Changes

The Dockerfile now copies `elixir/serviceradar_core` before building `web-ng`:

```dockerfile
# Copy shared library first
COPY elixir/serviceradar_core ./elixir/serviceradar_core

# Then copy web-ng
COPY web-ng ./web-ng
```

### Testing

For tests using `Ecto.Adapters.SQL` directly (sandbox, raw queries), use `ServiceRadar.Repo`:

```elixir
# For sandbox operations
Ecto.Adapters.SQL.Sandbox.mode(ServiceRadar.Repo, :manual)

# For raw SQL queries
Ecto.Adapters.SQL.query!(ServiceRadar.Repo, "SELECT 1", [])
```

## Testing

```bash
# Run unit tests (no database required)
mix test --no-start

# Run the complete integration suite through the guarded Bazel lifecycle documented in
# ../../.agents/skills/srql-fixtures-db-tests/SKILL.md. It provisions one disposable
# sr_core_test_<run-id>_<lane> clone per lane on srql-fixtures and tears them down.

# A focused Mix test may use a separately created disposable srql-fixtures scratch database as
# documented by that same workflow. Never point a test command at demo, production, or the shared
# srql_fixture database itself.
```

### Telemetry integration tests

The Bazel integration lanes stage a test-only Rust executable. It runs the
writer's transforms with the supplied payload, then returns binary COPY or
Stream Load rows to the test process. Only that process uses the sandbox
connection. The helper opens no NATS connection and does not test delivery
of alert candidates to Core.

Before focused Mix integration tests, run the following from the workspace
root, keeping the same absolute `CARGO_TARGET_DIR` (or leaving it unset) in
both commands. Use an isolated fixture database as described above. Match the
test configuration by enabling alert evaluation for this process.

```bash
sfw cargo build --locked -p serviceradar-telemetry-writer --example telemetry_row_fixture
cd elixir/serviceradar_core
SERVICERADAR_ALERT_EVALUATION_MODE=active MIX_ENV=test mix test \
  test/serviceradar/events/ocsf_event_publisher_db_test.exs \
  test/serviceradar/webrtc/relay_monitor/alerts_db_test.exs
```

## License

Apache-2.0
