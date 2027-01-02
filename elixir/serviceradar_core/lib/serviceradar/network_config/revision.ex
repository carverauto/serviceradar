defmodule ServiceRadar.NetworkConfig.Revision do
  @moduledoc """
  Content-addressed verbatim running or startup config for a canonical device.

  Keyed by `(device_uid, config_kind, content_hash)` where `content_hash` is
  computed over a volatile-header-normalized view while `body` remains 100%
  verbatim and unaltered so rollbacks never break AAA/SNMP/BGP/TACACS/local
  secrets. Access is gated behind `ncm.configs.view` (plus system bypass) and
  `body` is marked `sensitive? true` so `inspect/1` and AshAdmin redact it.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @write_check {ActorHasPermission, permission: "ncm.diagnostics.run"}

  @summary_fields [
    :id,
    :device_uid,
    :source,
    :config_kind,
    :retrieved_at,
    :last_verified_at,
    :content_hash,
    :parser_version,
    :vendor_syntax,
    :config_format,
    :transport_used,
    :secrets_masked,
    :external_revision_id,
    :yang_models,
    :scope_paths,
    :stanza_count,
    :includes_implicit_defaults,
    :inserted_at,
    :updated_at
  ]

  @spec summary_fields() :: [atom()]
  def summary_fields, do: @summary_fields

  postgres do
    table "network_config_revisions"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names device_kind_content_hash:
                           "network_config_revisions_device_kind_hash_uidx"
  end

  code_interface do
    define :create, action: :create
    define :get_by_id, action: :by_id, args: [:id]
    define :touch_verified, action: :touch_verified
    define :mark_secrets_masked, action: :mark_secrets_masked
    define :reconcile_v2, action: :reconcile_v2
    define :upgrade_implicit_defaults, action: :upgrade_implicit_defaults
    define :latest_for_device, action: :latest_for_device, args: [:device_uid]

    define :latest_for_device_and_kind,
      action: :latest_for_device_and_kind,
      args: [:device_uid, :config_kind]

    define :list_for_device, action: :for_device, args: [:device_uid]
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    create :create do
      accept [
        :device_uid,
        :source,
        :config_kind,
        :retrieved_at,
        :last_verified_at,
        :content_hash,
        :body,
        :parser_version,
        :vendor_syntax,
        :config_format,
        :transport_used,
        :secrets_masked,
        :external_revision_id,
        :yang_models,
        :scope_paths,
        :stanza_count,
        :includes_implicit_defaults
      ]

      upsert? true
      upsert_identity :device_kind_content_hash
      upsert_fields [:last_verified_at]
    end

    update :touch_verified do
      accept [:last_verified_at]
    end

    update :mark_secrets_masked do
      accept []
      change set_attribute(:secrets_masked, true)
    end

    update :reconcile_v2 do
      accept [:last_verified_at, :stanza_count, :vendor_syntax, :parser_version]
    end

    update :upgrade_implicit_defaults do
      accept [:includes_implicit_defaults, :last_verified_at]
      validate attribute_equals(:includes_implicit_defaults, true)
    end

    read :latest_for_device do
      argument :device_uid, :string, allow_nil?: false

      manual fn ash_query, _ecto_query, context ->
        device_uid = ash_query.arguments.device_uid
        resolve_latest_for_device_and_kind(device_uid, :running, context)
      end
    end

    read :latest_for_device_and_kind do
      argument :device_uid, :string, allow_nil?: false

      argument :config_kind, :atom,
        allow_nil?: false,
        constraints: [one_of: [:running, :startup, :scoped_gnmi]]

      manual fn ash_query, _ecto_query, context ->
        device_uid = ash_query.arguments.device_uid
        kind = ash_query.arguments.config_kind
        resolve_latest_for_device_and_kind(device_uid, kind, context)
      end
    end

    read :latest_revision_fallback do
      argument :device_uid, :string, allow_nil?: false

      argument :config_kind, :atom,
        allow_nil?: false,
        constraints: [one_of: [:running, :startup, :scoped_gnmi]]

      filter expr(device_uid == ^arg(:device_uid) and config_kind == ^arg(:config_kind))
      prepare build(sort: [retrieved_at: :desc, inserted_at: :desc], limit: 1)
    end

    read :for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))

      prepare build(
                sort: [retrieved_at: :desc, inserted_at: :desc],
                limit: 100,
                select: @summary_fields
              )
    end
  end

  defp resolve_latest_for_device_and_kind(device_uid, kind, context) do
    opts = if Map.has_key?(context, :actor), do: [actor: context.actor], else: []

    case Capture.latest_for_device_and_kind(device_uid, kind, opts) do
      {:ok, [%Capture{revision_id: rev_id} | _]} ->
        case __MODULE__.get_by_id(rev_id, opts) do
          {:ok, %__MODULE__{} = rev} -> {:ok, [rev]}
          {:error, reason} -> {:error, reason}
        end

      {:ok, []} ->
        __MODULE__
        |> Ash.Query.for_read(
          :latest_revision_fallback,
          %{device_uid: device_uid, config_kind: kind}
        )
        |> Ash.read(opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    action_with_permission(
      [
        :create,
        :touch_verified,
        :mark_secrets_masked,
        :reconcile_v2,
        :upgrade_implicit_defaults
      ],
      @write_check
    )

    action_with_permission(
      [
        :read,
        :by_id,
        :latest_for_device,
        :latest_for_device_and_kind,
        :latest_revision_fallback,
        :for_device
      ],
      @view_check
    )
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :source, :string do
      allow_nil? false
      public? true
    end

    attribute :config_kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:running, :startup, :scoped_gnmi]
    end

    attribute :retrieved_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :last_verified_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :content_hash, :string do
      allow_nil? false
      public? true
    end

    attribute :body, :string do
      allow_nil? false
      public? true
      sensitive? true
      constraints allow_empty?: true, trim?: false
    end

    attribute :parser_version, :string do
      allow_nil? false
      default "network_config_v2"
      public? true
    end

    attribute :vendor_syntax, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :config_format, :string do
      allow_nil? false
      default "cli_text"
      public? true
    end

    attribute :transport_used, :string do
      allow_nil? true
      public? true
    end

    attribute :secrets_masked, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :external_revision_id, :string do
      allow_nil? true
      public? true
    end

    attribute :yang_models, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :scope_paths, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :stanza_count, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :includes_implicit_defaults, :boolean do
      allow_nil? false
      default false
      public? true
    end

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :device_kind_content_hash, [:device_uid, :config_kind, :content_hash]
  end
end
