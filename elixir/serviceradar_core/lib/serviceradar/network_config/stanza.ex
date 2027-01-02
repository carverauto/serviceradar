defmodule ServiceRadar.NetworkConfig.Stanza do
  @moduledoc """
  Immutable hierarchical stanza extracted from a content-addressed verbatim
  `ServiceRadar.NetworkConfig.Revision`.

  Bodies remain 100% verbatim and marked `sensitive? true`; all reads require
  `ncm.configs.view` (or system bypass).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}

  postgres do
    table "network_config_stanzas"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  code_interface do
    define :create, action: :create
    define :list_by_revision, action: :by_revision, args: [:revision_id]
  end

  actions do
    defaults [:read]

    create :create do
      accept [
        :revision_id,
        :device_uid,
        :stanza_kind,
        :stanza_key,
        :parent_stanza_key,
        :ordinal,
        :line_start,
        :line_end,
        :body_hash,
        :body,
        :yang_path,
        :config_format,
        :facts
      ]
    end

    read :by_revision do
      argument :revision_id, :uuid, allow_nil?: false
      filter expr(revision_id == ^arg(:revision_id))
      prepare build(sort: [ordinal: :asc])
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:read, :by_revision], @view_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :revision_id, :uuid, allow_nil?: false, public?: true
    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :stanza_kind, :string, allow_nil?: false, public?: true
    attribute :stanza_key, :string, allow_nil?: false, public?: true
    attribute :parent_stanza_key, :string, allow_nil?: true, public?: true
    attribute :ordinal, :integer, allow_nil?: false, default: 0, public?: true
    attribute :line_start, :integer, allow_nil?: false, public?: true
    attribute :line_end, :integer, allow_nil?: false, public?: true
    attribute :body_hash, :string, allow_nil?: false, public?: true

    attribute :body, :string do
      allow_nil? false
      public? true
      sensitive? true
      constraints allow_empty?: true, trim?: false
    end

    attribute :yang_path, :string, allow_nil?: true, public?: true
    attribute :config_format, :string, allow_nil?: false, default: "cli_text", public?: true
    attribute :facts, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end
end
