defmodule ServiceRadar.Gnmi.GnmiTargetAssignment do
  @moduledoc """
  Compiled desired-state and sync status record for one gNMI target device
  within a collector pool.
  """

  use Ash.Resource,
    domain: ServiceRadar.Gnmi,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @manage_check {ActorHasPermission, permission: "settings.networks.manage"}
  @read_devices_check {ActorHasPermission, permission: "devices.view"}

  @compiled_fields [
    :profile_id,
    :override_id,
    :device_uid,
    :pool_id,
    :partition_id,
    :endpoint,
    :server_name,
    :tunnel_target_id,
    :connection_mode,
    :block_id,
    :revision,
    :enabled,
    :credential_secret_id,
    :credential_grant_id,
    :grant_expires_at,
    :sync_status,
    :last_update_at,
    :redacted_error
  ]

  postgres do
    table "gnmi_target_assignments"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :profile, on_delete: :delete
      reference :override, on_delete: :nilify
      reference :credential_secret, on_delete: :restrict
    end

    check_constraints do
      check_constraint :profile_id, "gnmi_target_assignments_source_present",
        message: "target assignment requires either profile_id or override_id"
    end
  end

  code_interface do
    define :list, action: :read
    define :get_by_id, action: :by_id, args: [:id]
    define :get_by_pool_device, action: :by_pool_device, args: [:pool_id, :device_uid]
    define :list_for_device, action: :for_device, args: [:device_uid]
    define :list_for_pool, action: :for_pool, args: [:pool_id]
    define :upsert_compiled, action: :upsert_compiled
    define :insert_compiled_if_absent, action: :insert_compiled_if_absent
    define :record_sync_status, action: :record_sync_status
    define :cache_capabilities, action: :cache_capabilities
    define :delete_assignment, action: :destroy
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_pool_device do
      argument :pool_id, :string, allow_nil?: false
      argument :device_uid, :string, allow_nil?: false
      get? true
      filter expr(pool_id == ^arg(:pool_id) and device_uid == ^arg(:device_uid))
    end

    read :for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [updated_at: :desc])
    end

    read :for_pool do
      argument :pool_id, :string, allow_nil?: false
      filter expr(pool_id == ^arg(:pool_id))
      prepare build(sort: [device_uid: :asc])
    end

    create :upsert_compiled do
      accept @compiled_fields
      upsert? true
      upsert_identity :unique_pool_device

      upsert_fields {:replace_all_except,
                     [:id, :inserted_at, :capabilities_cache, :last_puback_at, :gap_count]}
    end

    create :insert_compiled_if_absent do
      accept @compiled_fields
      upsert? true
      upsert_identity :unique_pool_device
      upsert_fields []
    end

    update :reconcile_compiled do
      accept [
        :profile_id,
        :override_id,
        :partition_id,
        :endpoint,
        :server_name,
        :tunnel_target_id,
        :connection_mode,
        :block_id,
        :revision,
        :credential_secret_id,
        :credential_grant_id,
        :grant_expires_at
      ]

      argument :reconciled_at, :utc_datetime_usec, allow_nil?: false

      change set_attribute(:enabled, true)
      change __MODULE__.ReconcileSyncStatus
    end

    update :project_synced do
      argument :event_time, :utc_datetime_usec, allow_nil?: false

      change atomic_update(:sync_status, expr(:synced))
      change atomic_update(:last_update_at, expr(^arg(:event_time)))
      change atomic_update(:last_puback_at, expr(^arg(:event_time)))
      change atomic_update(:redacted_error, expr(nil))
    end

    update :project_failed do
      argument :event_time, :utc_datetime_usec, allow_nil?: false
      argument :redacted_error, :string, allow_nil?: false

      change atomic_update(:sync_status, expr(:failed))
      change atomic_update(:last_update_at, expr(^arg(:event_time)))
      change atomic_update(:redacted_error, expr(^arg(:redacted_error)))
    end

    update :project_gap do
      argument :event_time, :utc_datetime_usec, allow_nil?: false

      change atomic_update(:gap_count, expr(gap_count + 1))
      change atomic_update(:last_update_at, expr(^arg(:event_time)))
    end

    update :record_sync_status do
      accept [
        :enabled,
        :sync_status,
        :last_update_at,
        :last_puback_at,
        :gap_count,
        :redacted_error
      ]
    end

    update :cache_capabilities do
      accept [:capabilities_cache]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @manage_check
      authorize_if @read_devices_check
    end

    action_type_with_permission([:create, :update, :destroy], @manage_check)
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :profile_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :override_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :pool_id, :string do
      allow_nil? false
      public? true
    end

    attribute :partition_id, :string do
      allow_nil? false
      default "default"
      public? true
    end

    attribute :endpoint, :string do
      allow_nil? false
      public? true
    end

    attribute :server_name, :string do
      allow_nil? true
      public? true
    end

    attribute :tunnel_target_id, :string do
      allow_nil? true
      public? true
    end

    attribute :connection_mode, :atom do
      allow_nil? false
      default :dial_in
      public? true
      constraints one_of: [:dial_in, :dial_out_grpctunnel]
    end

    attribute :block_id, :integer do
      allow_nil? false
      public? true
      constraints min: 0, max: 127
    end

    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :credential_secret_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :credential_grant_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :grant_expires_at, :utc_datetime do
      allow_nil? true
      public? true
    end

    attribute :sync_status, :atom do
      allow_nil? false
      default :pending
      public? true
      constraints one_of: [:pending, :synced, :failed, :disabled, :draining]
    end

    attribute :last_update_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :last_puback_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :gap_count, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
    end

    attribute :redacted_error, :string do
      allow_nil? true
      public? true
    end

    attribute :capabilities_cache, :map do
      allow_nil? false
      default %{}
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :profile, ServiceRadar.Gnmi.GnmiProfile do
      allow_nil? true
      public? true
      define_attribute? false
      source_attribute :profile_id
      destination_attribute :id
    end

    belongs_to :override, ServiceRadar.Gnmi.GnmiDeviceOverride do
      allow_nil? true
      public? true
      define_attribute? false
      source_attribute :override_id
      destination_attribute :id
    end

    belongs_to :credential_secret, ServiceRadar.Credentials.NetworkCredentialSecret do
      allow_nil? true
      public? true
      define_attribute? false
      source_attribute :credential_secret_id
      destination_attribute :id
    end
  end

  identities do
    identity :unique_pool_device, [:pool_id, :device_uid]
  end

  defmodule ReconcileSyncStatus do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context) do
      reconciled_at = Ash.Changeset.get_argument(changeset, :reconciled_at)
      data = changeset.data

      unchanged? =
        data.enabled == true and
          data.profile_id == Ash.Changeset.get_attribute(changeset, :profile_id) and
          data.override_id == Ash.Changeset.get_attribute(changeset, :override_id) and
          data.partition_id == Ash.Changeset.get_attribute(changeset, :partition_id) and
          data.revision == Ash.Changeset.get_attribute(changeset, :revision) and
          data.endpoint == Ash.Changeset.get_attribute(changeset, :endpoint) and
          data.server_name == Ash.Changeset.get_attribute(changeset, :server_name) and
          data.tunnel_target_id == Ash.Changeset.get_attribute(changeset, :tunnel_target_id) and
          data.connection_mode == Ash.Changeset.get_attribute(changeset, :connection_mode)

      newer_update? =
        match?(%DateTime{}, data.last_update_at) and
          DateTime.after?(data.last_update_at, reconciled_at)

      cond do
        unchanged? and data.sync_status == :synced ->
          changeset
          |> Ash.Changeset.force_change_attribute(:sync_status, :synced)
          |> Ash.Changeset.force_change_attribute(
            :last_update_at,
            data.last_update_at || reconciled_at
          )
          |> Ash.Changeset.force_change_attribute(:redacted_error, nil)

        unchanged? and data.sync_status == :failed and newer_update? ->
          changeset
          |> Ash.Changeset.force_change_attribute(:sync_status, :failed)
          |> Ash.Changeset.force_change_attribute(:last_update_at, data.last_update_at)
          |> Ash.Changeset.force_change_attribute(:redacted_error, data.redacted_error)

        true ->
          changeset
          |> Ash.Changeset.force_change_attribute(:sync_status, :pending)
          |> Ash.Changeset.force_change_attribute(
            :last_update_at,
            if(newer_update?, do: data.last_update_at, else: reconciled_at)
          )
          |> Ash.Changeset.force_change_attribute(:redacted_error, nil)
      end
    end

    @impl true
    def atomic(changeset, _opts, _context) do
      reconciled_at = Ash.Changeset.get_argument(changeset, :reconciled_at)

      unchanged =
        expr(
          enabled == true and
            ^field_matches_expr(changeset, :profile_id) and
            ^field_matches_expr(changeset, :override_id) and
            ^field_matches_expr(changeset, :partition_id) and
            ^field_matches_expr(changeset, :revision) and
            ^field_matches_expr(changeset, :endpoint) and
            ^field_matches_expr(changeset, :server_name) and
            ^field_matches_expr(changeset, :tunnel_target_id) and
            ^field_matches_expr(changeset, :connection_mode)
        )

      preserve_synced = expr(^unchanged and sync_status == :synced)

      preserve_failed =
        expr(
          ^unchanged and sync_status == :failed and
            not is_nil(last_update_at) and last_update_at > ^reconciled_at
        )

      {:atomic,
       %{
         sync_status:
           expr(
             if ^preserve_synced do
               :synced
             else
               if ^preserve_failed do
                 :failed
               else
                 :pending
               end
             end
           ),
         last_update_at:
           expr(
             if ^preserve_synced do
               if is_nil(last_update_at), do: ^reconciled_at, else: last_update_at
             else
               if not is_nil(last_update_at) and last_update_at > ^reconciled_at do
                 last_update_at
               else
                 ^reconciled_at
               end
             end
           ),
         redacted_error:
           expr(
             if ^preserve_failed do
               redacted_error
             end
           )
       }}
    end

    defp field_matches_expr(changeset, field) do
      case Map.fetch(changeset.attributes, field) do
        {:ok, nil} -> expr(is_nil(^ref(field)))
        {:ok, value} -> expr(not is_nil(^ref(field)) and ^ref(field) == ^value)
        :error -> expr(true)
      end
    end
  end
end
