defmodule ServiceRadar.Inventory.DeletedDeviceSighting do
  @moduledoc """
  What still finds a device that an operator deleted (change `keep-operator-deletions`, D3).

  One row per deleted device, observer kind and observer reference. The reference is the sweep
  group, discovery job, integration source, camera plugin assignment or agent id. Rows are
  written only by `ServiceRadar.Inventory.DeletedDeviceSightings` and are current state, not
  history: a repeat updates the row and raises `seen_count`.

  `:acknowledge` is used by "Keep deleted" (D5) and "Add as new device" (D4). `acknowledged` is
  computed by the database and is true while the reported hostname and MAC are the acknowledged
  ones; a new observer adds a new row.

  Restoring the device deletes its rows (trigger `trg_ocsf_devices_clear_deleted_sightings`).
  The retention purge keeps them.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Inventory.Changes.SetAcknowledgedBy
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @observer_kinds [:sweep, :mapper, :sync, :camera, :agent]

  @devices_view_check {ActorHasPermission, permission: "devices.view"}
  @devices_update_check {ActorHasPermission, permission: "devices.update"}

  postgres do
    table "deleted_device_sightings"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  code_interface do
    define :acknowledge, action: :acknowledge
  end

  actions do
    defaults [:read]

    update :acknowledge do
      description "Keep the device deleted and hide this sighting until its hostname or MAC changes."
      accept []

      change set_attribute(:acknowledged_at, &DateTime.utc_now/0)
      change SetAcknowledgedBy
      change atomic_update(:acknowledged_hostname, expr(hostname))
      change atomic_update(:acknowledged_mac, expr(mac))
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@devices_view_check)

    # The check that Device :soft_delete and :restore use: fleet-wide, no device group grant.
    action_type_with_permission(:update, @devices_update_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :observer_kind, :atom do
      allow_nil? false
      constraints one_of: @observer_kinds
      public? true
    end

    attribute :observer_ref, :string do
      allow_nil? false
      public? true
    end

    attribute :address, :string, public?: true

    attribute :hostname, :string do
      public? true
      description "Hostname the observer last reported, if any"
    end

    attribute :mac, :string do
      public? true
      description "MAC the observer last reported, if any"
    end

    attribute :first_seen_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :last_seen_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :seen_count, :integer, allow_nil?: false, public?: true

    attribute :acknowledged_at, :utc_datetime_usec, public?: true
    attribute :acknowledged_by, :string, public?: true
    attribute :acknowledged_hostname, :string, public?: true
    attribute :acknowledged_mac, :string, public?: true

    attribute :acknowledged, :boolean do
      allow_nil? false
      generated? true
      writable? false
      public? true
    end
  end

  identities do
    identity :unique_observer, [:device_uid, :observer_kind, :observer_ref]
  end

  @doc "The kinds of observer a sighting can name."
  @spec observer_kinds() :: [atom()]
  def observer_kinds, do: @observer_kinds
end
