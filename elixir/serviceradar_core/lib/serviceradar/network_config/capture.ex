defmodule ServiceRadar.NetworkConfig.Capture do
  @moduledoc """
  Chronological capture and change transition entry referencing a
  content-addressed `ServiceRadar.NetworkConfig.Revision`.

  Separating captures from revisions preserves rollback chronology (`A -> B -> A`)
  without duplicating revision bodies or overwriting `retrieved_at`.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @write_check {ActorHasPermission, permission: "ncm.diagnostics.run"}

  postgres do
    table "network_config_captures"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names unique_return_id: "network_config_captures_return_id_uidx"
  end

  code_interface do
    define :create, action: :create
    define :get_by_return_id, action: :by_return_id, args: [:return_id]
    define :list_for_device, action: :for_device, args: [:device_uid]

    define :latest_for_device_and_kind,
      action: :latest_for_device_and_kind,
      args: [:device_uid, :config_kind]

    define :list_recent_changes, action: :recent_changes
  end

  actions do
    defaults [:read]

    create :create do
      accept [
        :device_uid,
        :config_kind,
        :source,
        :transport_used,
        :config_format,
        :secrets_masked,
        :external_revision_id,
        :revision_id,
        :previous_revision_id,
        :captured_at,
        :changed,
        :lines_added,
        :lines_removed,
        :return_id,
        :execution_target_id,
        :metadata
      ]
    end

    read :by_return_id do
      argument :return_id, :string, allow_nil?: false
      get? true
      filter expr(return_id == ^arg(:return_id))
    end

    read :for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [captured_at: :desc, inserted_at: :desc, id: :desc], limit: 100)
    end

    read :latest_for_device_and_kind do
      argument :device_uid, :string, allow_nil?: false

      argument :config_kind, :atom,
        allow_nil?: false,
        constraints: [one_of: [:running, :startup, :scoped_gnmi]]

      filter expr(device_uid == ^arg(:device_uid) and config_kind == ^arg(:config_kind))
      prepare build(sort: [captured_at: :desc, inserted_at: :desc, id: :desc], limit: 1)
    end

    read :recent_changes do
      filter expr(changed == true)
      prepare build(sort: [captured_at: :desc, inserted_at: :desc, id: :desc], limit: 100)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:create], @write_check)

    action_with_permission(
      [:read, :by_return_id, :for_device, :latest_for_device_and_kind, :recent_changes],
      @view_check
    )
  end

  attributes do
    uuid_primary_key :id

    attribute :device_uid, :string, allow_nil?: false, public?: true

    attribute :config_kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:running, :startup, :scoped_gnmi]
    end

    attribute :source, :string, allow_nil?: false, public?: true
    attribute :transport_used, :string, allow_nil?: true, public?: true
    attribute :config_format, :string, allow_nil?: false, default: "cli_text", public?: true
    attribute :secrets_masked, :boolean, allow_nil?: false, default: false, public?: true
    attribute :external_revision_id, :string, allow_nil?: true, public?: true
    attribute :revision_id, :uuid, allow_nil?: false, public?: true
    attribute :previous_revision_id, :uuid, allow_nil?: true, public?: true
    attribute :captured_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :changed, :boolean, allow_nil?: false, default: true, public?: true
    attribute :lines_added, :integer, allow_nil?: false, default: 0, public?: true
    attribute :lines_removed, :integer, allow_nil?: false, default: 0, public?: true
    attribute :return_id, :string, allow_nil?: true, public?: true
    attribute :execution_target_id, :uuid, allow_nil?: true, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_return_id, [:return_id]
  end
end
