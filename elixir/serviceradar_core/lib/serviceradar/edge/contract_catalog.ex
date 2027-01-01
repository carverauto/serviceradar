defmodule ServiceRadar.Edge.ContractCatalog do
  @moduledoc """
  Core's knowledge of each output contract it can sign and project: the authority model, the
  route, the per-record bounds, the payload message, the projector and, for a standing grant,
  the package identity its records name.

  The catalog is the release's contract registry. `ServiceRadar.Edge.ContractBundle` derives
  each contract's bundle digest, and the registry snapshot digest, from these entries alone, and
  `ServiceRadar.Edge.ContractRegistry` records them as a signed registry epoch. Adding a contract
  is one entry here plus its projector module, and a projector module is needed only when the
  contract's destination is new.

    * `:sweep_lease` contracts are signed per lease by the sweep lease machinery.
    * `:standing_grant` contracts are issued per agent by `ServiceRadar.Edge.OutputGrants`.

  `projection_revision` is strictly monotonic per `(contract_id, contract_version)`. Any change
  to an entry at the same `contract_version`, including a revert to earlier values, and any
  change to how its records project, MUST bump it. The golden test
  (`test/serviceradar/edge/contract_bundle_golden_test.exs`) fails until the bump and the new
  digest are recorded. A change projectors cannot read alongside the old bundle MUST bump
  `contract_version` instead.
  """

  alias ServiceRadar.Edge.MetricsBatchProjection
  alias ServiceRadar.Edge.Projectors.AddonRecord
  alias ServiceRadar.Edge.Projectors.BumblebeeScan
  alias ServiceRadar.Edge.Projectors.EndpointInventory
  alias ServiceRadar.Edge.Projectors.FlowAttribution
  alias ServiceRadar.Edge.Projectors.K8sPublicEndpoints
  alias ServiceRadar.Edge.Projectors.MapperDevices
  alias ServiceRadar.Edge.Projectors.MapperInterfaces
  alias ServiceRadar.Edge.Projectors.MapperL2Inventory
  alias ServiceRadar.Edge.Projectors.MapperRoutingSnapshot
  alias ServiceRadar.Edge.Projectors.MapperTopology
  alias ServiceRadar.Edge.Projectors.NetprobeDiscovery
  alias ServiceRadar.Edge.Projectors.OtlpRelay
  alias ServiceRadar.Edge.Projectors.RecoveryControl
  alias ServiceRadar.Edge.Projectors.ScheduledMtrTrace
  alias ServiceRadar.Edge.Projectors.SweepObservation
  alias ServiceRadar.Edge.Projectors.SyncPage
  alias ServiceRadar.Edge.Projectors.TelemetryBatch
  alias ServiceRadar.Edge.Projectors.UnleasedSweepResults
  alias ServiceRadar.Edge.Projectors.WasmPluginResult
  alias ServiceRadar.Edge.Projectors.WorkloadIdentity
  alias ServiceRadar.Edge.RecoveryProjectionCost

  @type ref :: {String.t(), pos_integer()}
  @type projection_mode :: :current_state_only | :mixed | :time_series_only
  @type entry :: %{
          required(:ref) => ref(),
          required(:authority) => :sweep_lease | :standing_grant,
          required(:payload) => module(),
          required(:projection_revision) => pos_integer(),
          required(:route_profile) => atom(),
          required(:traffic_class) => atom(),
          required(:partition_rule) => atom(),
          required(:cost_model_version) => pos_integer(),
          required(:projector) => module(),
          required(:max_projected_rows) => pos_integer(),
          required(:write_bytes_per_row) => pos_integer(),
          optional(:max_projected_write_bytes) => pos_integer(),
          optional(:package_id) => String.t()
        }

  # Durable bulk is the default; recovery explicitly reserves its control route.
  # Both use cost model 1 and the network-scope partition rule.
  @durable_bulk %{
    route_profile: :EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
    traffic_class: :EDGE_RECORD_TRAFFIC_CLASS_BULK,
    partition_rule: :network_scope_v1,
    cost_model_version: 1
  }

  @entries [
    %{
      ref: {"serviceradar.edge.recovery_control", 1},
      payload: Serviceradar.Edge.V1.EdgeRecoveryControlPayloadV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: RecoveryControl,
      route_profile: :EDGE_RECORD_ROUTE_PROFILE_RECOVERY_CONTROL_V1,
      max_projected_rows: RecoveryProjectionCost.max_rows(),
      write_bytes_per_row: 32_768,
      max_projected_write_bytes: RecoveryProjectionCost.max_bytes(),
      package_id: "serviceradar.agent.recovery"
    },
    %{
      ref: {"serviceradar.sweep.observation", 1},
      payload: Serviceradar.Edge.V1.SweepObservationBatchV1,
      projection_revision: 2,
      authority: :sweep_lease,
      projector: SweepObservation,
      max_projected_rows: 10_000,
      write_bytes_per_row: 2_048
    },
    %{
      ref: {"serviceradar.metrics.batch", 1},
      payload: Serviceradar.Metric.V1.MetricBatch,
      projection_revision: 1,
      authority: :standing_grant,
      projector: MetricsBatchProjection,
      max_projected_rows: 10_000,
      write_bytes_per_row: 1_024,
      package_id: "serviceradar.agent.metrics"
    },
    %{
      ref: {"serviceradar.sweep.unleased_results", 1},
      payload: Serviceradar.Edge.V1.UnleasedSweepResultsBatchV1,
      projection_revision: 3,
      authority: :standing_grant,
      projector: UnleasedSweepResults,
      max_projected_rows: 10_000,
      write_bytes_per_row: 2_048,
      package_id: "serviceradar.agent.sweep_results"
    },
    %{
      ref: {"serviceradar.telemetry.batch", 1},
      payload: Serviceradar.Agent.Addon.V1.TelemetryBatch,
      projection_revision: 3,
      authority: :standing_grant,
      projector: TelemetryBatch,
      max_projected_rows: 10_000,
      write_bytes_per_row: 8_192,
      package_id: "serviceradar.agent.telemetry"
    },
    %{
      ref: {"serviceradar.mtr.scheduled_trace", 1},
      payload: Serviceradar.Edge.V1.AgentScheduledMtrTraceBatchV1,
      projection_revision: 2,
      authority: :standing_grant,
      projector: ScheduledMtrTrace,
      max_projected_rows: 1_000,
      write_bytes_per_row: 2_048,
      package_id: "serviceradar.agent.mtr"
    },
    %{
      ref: {"serviceradar.netprobe.flow_attribution", 1},
      payload: Serviceradar.Agent.Netprobe.V1.FlowAttributionEventBatch,
      projection_revision: 1,
      authority: :standing_grant,
      projector: FlowAttribution,
      max_projected_rows: 4_096,
      write_bytes_per_row: 983_029,
      package_id: "serviceradar.agent.flow_attribution"
    },
    %{
      ref: {"serviceradar.otlp.relay", 1},
      payload: Serviceradar.Agent.Addon.V1.OtlpRelayFrame,
      projection_revision: 1,
      authority: :standing_grant,
      projector: OtlpRelay,
      max_projected_rows: 1_024,
      write_bytes_per_row: 512,
      max_projected_write_bytes: 524_288,
      package_id: "serviceradar.agent.otlp_relay"
    },
    %{
      # One add-on record per edge record. The write bound is the edge record ceiling
      # (512 KiB), above the largest record: a 256 KiB payload plus the add-on's identity.
      ref: {"serviceradar.addon.record", 1},
      payload: Serviceradar.Edge.V1.AddonRecordV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: AddonRecord,
      max_projected_rows: 1,
      write_bytes_per_row: 524_288,
      package_id: "serviceradar.agent.addon_record"
    },
    %{
      ref: {"serviceradar.plugin_results.batch", 1},
      payload: Serviceradar.Edge.V1.WasmPluginResultBatchV1,
      projection_revision: 3,
      authority: :standing_grant,
      projector: WasmPluginResult,
      max_projected_rows: 10_000,
      write_bytes_per_row: 16_384,
      package_id: "serviceradar.agent.plugin_results"
    },
    %{
      ref: {"serviceradar.mapper.devices.batch", 1},
      payload: Serviceradar.Edge.V1.MapperDeviceBatchV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: MapperDevices,
      max_projected_rows: 10_000,
      write_bytes_per_row: 16_384,
      package_id: "serviceradar.agent.mapper"
    },
    %{
      ref: {"serviceradar.mapper.interfaces.batch", 1},
      payload: Serviceradar.Edge.V1.MapperInterfaceBatchV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: MapperInterfaces,
      max_projected_rows: 10_000,
      write_bytes_per_row: 8_192,
      package_id: "serviceradar.agent.mapper"
    },
    %{
      ref: {"serviceradar.mapper.topology.batch", 1},
      payload: Serviceradar.Edge.V1.MapperTopologyBatchV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: MapperTopology,
      max_projected_rows: 10_000,
      write_bytes_per_row: 8_192,
      package_id: "serviceradar.agent.mapper"
    },
    %{
      ref: {"serviceradar.mapper.l2_inventory.snapshot", 1},
      payload: Serviceradar.Edge.V1.AddonRecordV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: MapperL2Inventory,
      max_projected_rows: 1,
      write_bytes_per_row: 524_288,
      package_id: "serviceradar.agent.mapper"
    },
    %{
      ref: {"serviceradar.mapper.routing.snapshot", 1},
      payload: Serviceradar.Edge.V1.AddonRecordV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: MapperRoutingSnapshot,
      max_projected_rows: 1,
      write_bytes_per_row: 524_288,
      package_id: "serviceradar.agent.mapper"
    },
    %{
      ref: {"serviceradar.netprobe.discovery.batch", 1},
      payload: Serviceradar.Edge.V1.NetprobeDiscoveryBatchV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: NetprobeDiscovery,
      max_projected_rows: 10_000,
      write_bytes_per_row: 8_192,
      package_id: "serviceradar.agent.netprobe"
    },
    %{
      ref: {"serviceradar.sync.page.batch", 1},
      payload: Serviceradar.Edge.V1.SyncPageBatchV1,
      projection_revision: 1,
      authority: :standing_grant,
      projector: SyncPage,
      max_projected_rows: 10_000,
      write_bytes_per_row: 16_384,
      package_id: "serviceradar.agent.sync"
    },
    %{
      ref: {"serviceradar.workload_identity.snapshot", 1},
      payload: Serviceradar.Edge.V1.WorkloadIdentitySnapshotV1,
      projection_revision: 2,
      authority: :standing_grant,
      projector: WorkloadIdentity,
      max_projected_rows: 10_000,
      write_bytes_per_row: 8_192,
      package_id: "serviceradar.agent.workload_identity"
    },
    %{
      ref: {"serviceradar.k8s.public_endpoints.snapshot", 1},
      payload: Serviceradar.Edge.V1.K8sPublicEndpointsSnapshotV1,
      projection_revision: 2,
      authority: :standing_grant,
      projector: K8sPublicEndpoints,
      max_projected_rows: 10_000,
      write_bytes_per_row: 8_192,
      package_id: "serviceradar.agent.k8s_public_endpoints"
    },
    %{
      ref: {"serviceradar.endpoint_inventory.scan", 1},
      payload: Serviceradar.Edge.V1.EndpointInventoryScanPayloadV1,
      projection_revision: 4,
      authority: :standing_grant,
      projector: EndpointInventory,
      max_projected_rows: 1,
      write_bytes_per_row: 16_384,
      package_id: "serviceradar.agent.endpoint_inventory"
    },
    %{
      ref: {"serviceradar.bumblebee.scan", 1},
      payload: Serviceradar.Edge.V1.BumblebeeScanPayloadV1,
      projection_revision: 2,
      authority: :standing_grant,
      projector: BumblebeeScan,
      max_projected_rows: 10_000,
      write_bytes_per_row: 16_384,
      package_id: "serviceradar.agent.bumblebee"
    }
  ]

  @entries Enum.map(@entries, &Map.merge(@durable_bulk, &1))
  @by_ref Map.new(@entries, &{&1.ref, &1})

  # Late-admission current-state gating classification (openspec
  # add-edge-production-time-admission, Decision 7). Kept outside @entries so
  # ContractBundle digests remain unchanged.
  @projection_modes %{
    {"serviceradar.edge.recovery_control", 1} => :time_series_only,
    {"serviceradar.sweep.observation", 1} => :mixed,
    {"serviceradar.metrics.batch", 1} => :time_series_only,
    {"serviceradar.sweep.unleased_results", 1} => :mixed,
    {"serviceradar.telemetry.batch", 1} => :mixed,
    {"serviceradar.mtr.scheduled_trace", 1} => :mixed,
    {"serviceradar.netprobe.flow_attribution", 1} => :time_series_only,
    {"serviceradar.otlp.relay", 1} => :time_series_only,
    {"serviceradar.addon.record", 1} => :time_series_only,
    {"serviceradar.plugin_results.batch", 1} => :mixed,
    {"serviceradar.mapper.devices.batch", 1} => :current_state_only,
    {"serviceradar.mapper.interfaces.batch", 1} => :current_state_only,
    {"serviceradar.mapper.topology.batch", 1} => :current_state_only,
    {"serviceradar.mapper.l2_inventory.snapshot", 1} => :current_state_only,
    {"serviceradar.mapper.routing.snapshot", 1} => :current_state_only,
    {"serviceradar.netprobe.discovery.batch", 1} => :current_state_only,
    {"serviceradar.sync.page.batch", 1} => :current_state_only,
    {"serviceradar.workload_identity.snapshot", 1} => :current_state_only,
    {"serviceradar.k8s.public_endpoints.snapshot", 1} => :current_state_only,
    {"serviceradar.endpoint_inventory.scan", 1} => :current_state_only,
    {"serviceradar.bumblebee.scan", 1} => :current_state_only
  }

  @doc "Every catalog entry, in catalog order."
  @spec entries() :: [entry()]
  def entries, do: @entries

  @doc "The catalog entry of a contract."
  @spec fetch(ref()) :: {:ok, entry()} | :error
  def fetch(ref), do: Map.fetch(@by_ref, ref)

  @doc "The projector of a contract."
  @spec projector(ref()) :: {:ok, module()} | :error
  def projector(ref) do
    with {:ok, entry} <- fetch(ref), do: {:ok, entry.projector}
  end

  @doc """
  The late-admission projection classification of a contract:
  `:current_state_only`, `:mixed`, or `:time_series_only`.
  """
  @spec projection_mode(ref()) :: {:ok, projection_mode()} | :error
  def projection_mode(ref), do: Map.fetch(@projection_modes, ref)

  @doc "Every contract core issues standing grants for, in catalog order."
  @spec standing_grant_refs() :: [ref()]
  def standing_grant_refs do
    for %{authority: :standing_grant, ref: ref} <- @entries, do: ref
  end
end
