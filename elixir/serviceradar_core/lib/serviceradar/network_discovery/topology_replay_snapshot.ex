defmodule ServiceRadar.NetworkDiscovery.TopologyReplaySnapshot do
  @moduledoc """
  Compact periodic snapshot of canonical topology nodes and directional link
  utilization/error telemetry used by historical Backbone NetMap replay.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkDiscovery,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkDiscovery.TopologyReplay
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  postgres do
    table "topology_replay_snapshots"
    schema "platform"
    repo ServiceRadar.Repo

    check_constraints do
      check_constraint :snapshot_version, "topology_replay_snapshots_bounds_check",
        check: "snapshot_version >= 1 AND node_count >= 0 AND edge_count >= 0"
    end
  end

  actions do
    defaults [:read]

    create :create do
      accept [
        :captured_at,
        :snapshot_version,
        :node_count,
        :edge_count,
        :nodes,
        :edges
      ]
    end

    read :list_range do
      argument :start_at, :utc_datetime_usec, allow_nil?: false
      argument :end_at, :utc_datetime_usec, allow_nil?: false

      argument :limit, :integer do
        allow_nil? false
        default 120
        constraints min: 1, max: 500
      end

      filter expr(captured_at >= ^arg(:start_at) and captured_at <= ^arg(:end_at))

      prepare fn query, _context ->
        limit = Ash.Query.get_argument(query, :limit) || 120

        query
        |> Ash.Query.sort(captured_at: :asc, id: :asc)
        |> Ash.Query.limit(limit)
      end
    end

    action :prune_before, :integer do
      argument :cutoff, :utc_datetime_usec, allow_nil?: false

      argument :limit, :integer do
        allow_nil? false
        default 500
        constraints min: 1, max: 1000
      end

      run fn input, _context ->
        {:ok,
         TopologyReplay.delete_snapshots_before(
           input.arguments.cutoff,
           input.arguments.limit
         )}
      end
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if {ActorHasPermission, permission: "devices.view"}
      authorize_if {ActorHasPermission, permission: "settings.networks.manage"}
    end

    policy action([:create, :prune_before]) do
      authorize_if {ActorHasPermission, permission: "settings.networks.manage"}
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :captured_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :snapshot_version, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1
    end

    attribute :node_count, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
    end

    attribute :edge_count, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
    end

    attribute :nodes, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :edges, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    create_timestamp :inserted_at
  end
end
