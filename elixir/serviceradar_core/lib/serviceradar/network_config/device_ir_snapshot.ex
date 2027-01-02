defmodule ServiceRadar.NetworkConfig.DeviceIrSnapshot do
  @moduledoc """
  Canonical `#DeviceConfig` IR projection snapshot
  (`platform.ncm_device_ir_snapshots`) tied to a verbatim
  `NetworkConfig.Revision` and active `CuePack`.

  Both `ir_json` and verbatim `unmodeled_stanzas` are RBAC-gated behind
  `ncm.configs.view` (matching `NetworkConfig.Revision.body`), while modeled
  `#DeviceConfig` secret fields represent posture via `#SecretMeta`
  (`present`, `format`, `sha256_prefix`) by CUE schema design. Search
  projections remain scrubbed by CNPG's `platform.ncm_scrub_searchable/2`.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @write_check {ActorHasPermission, permission: "ncm.diagnostics.run"}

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
        unmodeled = Ash.Changeset.get_attribute(changeset, :unmodeled_stanzas)

        cond do
          not is_map(ir) ->
            {:error, field: :ir_json, message: "must be a map"}

          not is_list(unmodeled) or not Enum.all?(unmodeled, &is_map/1) ->
            {:error, field: :unmodeled_stanzas, message: "must be a list of maps"}

          true ->
            :ok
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

    # RBAC-gated behind `ncm.configs.view`; modeled secrets use `#SecretMeta`
    # by CUE schema design and `unmodeled_stanzas` are preserved verbatim.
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
