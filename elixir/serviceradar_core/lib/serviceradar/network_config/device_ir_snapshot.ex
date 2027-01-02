defmodule ServiceRadar.NetworkConfig.DeviceIrSnapshot do
  @moduledoc """
  Secret-redacted canonical `#DeviceConfig` IR projection snapshot
  (`platform.ncm_device_ir_snapshots`) tied to a verbatim
  `NetworkConfig.Revision` and active `CuePack`.

  Enforces secret redaction before persistence: secret-classified fields may
  only carry `#SecretMeta` (`present`, `format`, `sha256_prefix`), raw secret
  keys (camelCase or snake_case) are rejected, and `unmodeled_stanzas` raw
  snippets must have secret values scrubbed to `<redacted>`.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkConfig.DeviceIrSnapshot.Redaction
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @write_check {ActorHasPermission, permission: "ncm.diagnostics.run"}

  defdelegate scrub_unmodeled_stanzas(stanzas), to: Redaction
  defdelegate scrub_secret_text(text), to: Redaction
  defdelegate validate_redacted_ir(ir), to: Redaction
  defdelegate validate_redacted_unmodeled_stanzas(stanzas), to: Redaction

  postgres do
    table "ncm_device_ir_snapshots"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names unique_revision_pack: "ncm_device_ir_snapshots_rev_pack_uidx"
  end

  code_interface do
    define :get_by_id, action: :by_id, args: [:id]

    define :by_revision_and_pack,
      action: :by_revision_and_pack,
      args: [:revision_id, :cue_pack_id, :cue_pack_version]

    define :upsert_snapshot, action: :upsert_snapshot
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_revision_and_pack do
      argument :revision_id, :uuid, allow_nil?: false
      argument :cue_pack_id, :uuid, allow_nil?: false
      argument :cue_pack_version, :string, allow_nil?: false
      get? true

      filter expr(
               revision_id == ^arg(:revision_id) and
                 cue_pack_id == ^arg(:cue_pack_id) and
                 cue_pack_version == ^arg(:cue_pack_version)
             )
    end

    create :upsert_snapshot do
      accept ~w(
        device_uid revision_id cue_pack_id cue_pack_version config_kind vendor_syntax
        syntax_family content_hash ir_hash includes_implicit_defaults ir_json
        unmodeled_stanzas external_dependencies hygiene_findings projected_at
      )a

      upsert? true
      upsert_identity :unique_revision_pack

      upsert_fields ~w(
        content_hash ir_hash includes_implicit_defaults ir_json unmodeled_stanzas
        external_dependencies hygiene_findings projected_at
      )a

      upsert_condition expr(
                         includes_implicit_defaults == false or
                           upsert_conflict(:includes_implicit_defaults) == true
                       )

      return_skipped_upsert? true

      validate fn changeset, _ctx ->
        ir = Ash.Changeset.get_attribute(changeset, :ir_json)
        unmodeled = Ash.Changeset.get_attribute(changeset, :unmodeled_stanzas) || []

        with :ok <- validate_redacted_ir(ir),
             :ok <- validate_redacted_unmodeled_stanzas(unmodeled) do
          :ok
        else
          {:error, reason} ->
            {:error,
             field: :ir_json, message: "secret redaction guard failed: #{inspect(reason)}"}
        end
      end
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    action_with_permission(
      [:read, :by_id, :by_revision_and_pack],
      @view_check
    )

    action_with_permission([:upsert_snapshot], @write_check)
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :revision_id, :uuid, allow_nil?: false, public?: true
    attribute :cue_pack_id, :uuid, allow_nil?: true, public?: true
    attribute :cue_pack_version, :string, allow_nil?: false, public?: true

    attribute :config_kind, :atom,
      allow_nil?: false,
      public?: true,
      constraints: [one_of: [:running, :startup, :scoped_gnmi]]

    attribute :vendor_syntax, :string, allow_nil?: false, public?: true
    attribute :syntax_family, :string, allow_nil?: false, public?: true
    attribute :content_hash, :string, allow_nil?: false, public?: true
    attribute :ir_hash, :string, allow_nil?: false, public?: true

    attribute :includes_implicit_defaults, :boolean,
      allow_nil?: false,
      default: false,
      public?: true

    attribute :ir_json, :map, allow_nil?: false, default: %{}, public?: true
    attribute :unmodeled_stanzas, {:array, :map}, allow_nil?: false, default: [], public?: true

    attribute :external_dependencies, {:array, :map},
      allow_nil?: false,
      default: [],
      public?: true

    attribute :hygiene_findings, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :projected_at, :utc_datetime_usec, allow_nil?: false, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_revision_pack, [:revision_id, :cue_pack_id, :cue_pack_version]
  end
end
