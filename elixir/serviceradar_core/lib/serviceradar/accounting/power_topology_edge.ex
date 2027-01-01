defmodule ServiceRadar.Accounting.PowerTopologyEdge do
  @moduledoc """
  Directed edge in the datacenter power distribution chain:
  `utility_meter -> ups -> ats -> busway -> rpp -> pdu -> rack_outlet -> device`.
  """

  use Ash.Resource,
    domain: ServiceRadar.Accounting,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "accounting.view"}
  @manage_check {ActorHasPermission, permission: "accounting.manage"}

  postgres do
    table "power_topology_edges"
    repo ServiceRadar.Repo
    schema "platform"

    identity_index_names unique_edge: "power_topology_edges_src_tgt_phase_feed_idx"

    check_constraints do
      check_constraint :source_kind,
        name: "power_topology_edges_source_kind_check",
        message: "must be a valid power topology node kind"

      check_constraint :target_kind,
        name: "power_topology_edges_target_kind_check",
        message: "must be a valid power topology node kind"

      check_constraint :target_uid,
        name: "power_topology_edges_no_self_loop_check",
        message: "self-loops are not allowed in power topology"
    end
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      get_by [:id]
    end

    create :create do
      accept [
        :source_uid,
        :source_kind,
        :source_label,
        :target_uid,
        :target_kind,
        :target_label,
        :phase,
        :feed,
        :rated_kw,
        :rated_amps,
        :metadata
      ]
    end

    update :update do
      accept [
        :source_label,
        :target_label,
        :phase,
        :feed,
        :rated_kw,
        :rated_amps,
        :metadata
      ]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@view_check)
    action_type_with_permission([:create, :update, :destroy], @manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :source_uid, :string, allow_nil?: false, public?: true

    attribute :source_kind, :string do
      allow_nil? false
      public? true
      constraints match: ~r/^(utility_meter|ups|ats|busway|rpp|pdu|rack_outlet|device)$/
    end

    attribute :source_label, :string, public?: true
    attribute :target_uid, :string, allow_nil?: false, public?: true

    attribute :target_kind, :string do
      allow_nil? false
      public? true
      constraints match: ~r/^(utility_meter|ups|ats|busway|rpp|pdu|rack_outlet|device)$/
    end

    attribute :target_label, :string, public?: true
    attribute :phase, :string, public?: true
    attribute :feed, :string, public?: true
    attribute :rated_kw, :decimal, public?: true
    attribute :rated_amps, :decimal, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_edge, [:source_uid, :target_uid, :phase, :feed], nils_distinct?: false
  end
end
