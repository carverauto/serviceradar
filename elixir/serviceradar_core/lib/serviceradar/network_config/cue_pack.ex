defmodule ServiceRadar.NetworkConfig.CuePack do
  @moduledoc """
  Data-only CUE vendor projection pack (`platform.ncm_cue_packs`) governing AST
  projection into canonical `#DeviceConfig` IR, hygiene checks, CVE rule
  definitions, semantic diffing, and egress rendering.

  Writes fail closed: public `:create` enforces Ed25519 `.srpack` `UploadSignature`
  verification and CUE validation at the resource boundary, unsigned built-in
  `:seed` is restricted to trusted system actors, and `:activate` verifies
  provenance and CUE validity before activating.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadar.Catalog.UploadSignature
  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePackArchive
  alias ServiceRadar.Policies.Checks.ActorHasPermission
  alias ServiceRadar.Repo

  require Ecto.Query

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @manage_check {ActorHasPermission, permission: "ncm.cue_packs.manage"}

  @vendor_syntax_regex ~r/\A(?:[a-z0-9][a-z0-9_.-]{0,62}[a-z0-9]|[a-z0-9])\z/
  @supported_syntax_families ~w(indent brace set xml json_ietf)
  @supported_egress_formats ~w(cli xml json_ietf)

  @spec valid_vendor_syntax?(term()) :: boolean()
  def valid_vendor_syntax?(vendor) when is_binary(vendor) do
    vendor != "unknown" and Regex.match?(@vendor_syntax_regex, vendor)
  end

  def valid_vendor_syntax?(_), do: false

  @spec supported_syntax_families() :: [String.t()]
  def supported_syntax_families, do: @supported_syntax_families

  @spec supported_egress_formats() :: [String.t()]
  def supported_egress_formats, do: @supported_egress_formats

  @doc "Returns the root `priv/cue` directory containing `cue.mod`, `schema`, and `packs`."
  @spec cue_priv_dir() :: String.t()
  def cue_priv_dir do
    case :code.priv_dir(:serviceradar_core) do
      {:error, _} ->
        Path.expand("../../../../priv/cue", __DIR__)

      dir ->
        Path.join(List.to_string(dir), "cue")
    end
  end

  @doc "Assembles a complete virtual CUE module bundle for `serviceradar-cue-eval`."
  @spec bundle_files(map(), keyword()) :: map()
  def bundle_files(cue_sources, opts \\ []) when is_map(cue_sources) do
    priv = Keyword.get(opts, :cue_priv_dir, cue_priv_dir())
    module_cue = File.read!(Path.join([priv, "cue.mod", "module.cue"]))
    schema_cue = File.read!(Path.join([priv, "schema", "device_config.cue"]))

    normalized_sources =
      Map.new(cue_sources, fn {k, v} -> {to_string(k), to_string(v)} end)

    normalized_sources
    |> Map.put("cue.mod/module.cue", module_cue)
    |> Map.put("schema/device_config.cue", schema_cue)
  end

  @doc "Computes deterministic SHA-256 content hash over canonical `cue_sources` and `manifest`."
  @spec compute_content_hash(map(), map()) :: String.t()
  def compute_content_hash(cue_sources, manifest \\ %{})
      when is_map(cue_sources) and is_map(manifest) do
    payload =
      UploadSignature.canonical_json(%{
        "cue_sources" => cue_sources,
        "manifest" => manifest
      })

    :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower)
  end

  postgres do
    table "ncm_cue_packs"
    repo Repo
    schema "platform"
    migrate? false

    identity_index_names unique_pack_version: "ncm_cue_packs_pack_version_uidx",
                         unique_name_version: "ncm_cue_packs_name_version_uidx"
  end

  code_interface do
    define :create, action: :create
    define :seed, action: :seed
    define :activate, action: :activate
    define :deactivate, action: :deactivate
    define :destroy, action: :destroy
    define :get_by_id, action: :by_id, args: [:id]
    define :active_for_vendor, action: :active_for_vendor, args: [:vendor_syntax, :syntax_family]
    define :list_enabled, action: :enabled
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :enabled do
      filter expr(enabled == true)
    end

    read :active_for_vendor do
      argument :vendor_syntax, :string, allow_nil?: false
      argument :syntax_family, :string, allow_nil?: false
      get? true

      filter expr(
               vendor_syntax == ^arg(:vendor_syntax) and
                 syntax_family == ^arg(:syntax_family) and
                 active == true and enabled == true
             )
    end

    create :create do
      accept ~w(
        name pack_id version description vendor_syntax syntax_family egress_format
        cue_sources manifest enabled installed_by_actor_id metadata
      )a

      argument :archive_bytes, :binary, allow_nil?: false
      argument :upload_signature, :map, allow_nil?: false

      change &verify_signed_upload/2
      change &normalize_fields/2
      validate &validate_pack_fields/2
      change &validate_with_cue_eval/2
    end

    create :seed do
      accept ~w(
        name pack_id version description vendor_syntax syntax_family egress_format
        cue_sources manifest enabled active metadata
      )a

      upsert? true
      upsert_identity :unique_pack_version

      upsert_fields ~w(
        name description vendor_syntax syntax_family egress_format
        cue_sources manifest content_hash builtin enabled metadata
      )a

      change &force_builtin_seed_attrs/2
      change &normalize_fields/2
      validate &validate_pack_fields/2
      change &validate_with_cue_eval/2
      change &guard_seed_overwrite_and_invalidate_snapshots/2
    end

    update :activate do
      require_atomic? false
      accept []

      validate &validate_activation_provenance/2
      change set_attribute(:active, true)
      change set_attribute(:enabled, true)
      change &validate_with_cue_eval/2
      change &deactivate_sibling_active_pack/2
    end

    update :deactivate do
      accept []
      change set_attribute(:active, false)
    end
  end

  defp verify_signed_upload(changeset, ctx) do
    archive_bytes = Ash.Changeset.get_argument(changeset, :archive_bytes)
    signature = Ash.Changeset.get_argument(changeset, :upload_signature)
    source_ctx = Map.get(ctx, :source_context) || %{}

    trusted_keys =
      Map.get(source_ctx, :trusted_keys) ||
        Map.get(ctx, :trusted_keys) ||
        Application.get_env(:serviceradar_core, :cue_pack_trusted_keys, %{})

    case CuePackArchive.verify_signed_archive(archive_bytes, signature, trusted_keys) do
      {:ok, verified} ->
        apply_verified_archive(changeset, verified, signature)

      {:error, reason} ->
        Ash.Changeset.add_error(
          changeset,
          field: :cue_sources,
          message: "signed .srpack verification failed closed: #{inspect(reason)}"
        )
    end
  end

  defp apply_verified_archive(changeset, verified, signature) do
    manifest = verified.manifest

    expected = [
      name: manifest["name"],
      pack_id: manifest["id"],
      version: manifest["version"],
      vendor_syntax: manifest["vendor_syntax"],
      syntax_family: manifest["syntax_family"],
      egress_format: manifest["egress_format"] || "cli",
      cue_sources: verified.cue_files,
      manifest: manifest
    ]

    # Ash applies defaults before this change. Only compare caller-supplied fields.
    supplied = Map.drop(changeset.attributes, changeset.defaults)

    changeset =
      Enum.reduce(expected, changeset, fn {field, expected_val}, cs ->
        case Map.fetch(supplied, field) do
          {:ok, provided} when provided != expected_val ->
            Ash.Changeset.add_error(cs,
              field: field,
              message: "supplied #{field} does not match verified signed archive"
            )

          _ ->
            Ash.Changeset.force_change_attribute(cs, field, expected_val)
        end
      end)

    existing_meta = Ash.Changeset.get_attribute(changeset, :metadata) || %{}

    Ash.Changeset.force_change_attributes(changeset, %{
      description: manifest["description"],
      content_hash: verified.content_hash,
      signature: signature,
      signer_key_id: verified.signer_key_id,
      signature_verified: true,
      builtin: false,
      active: false,
      metadata: Map.put(existing_meta, "archive_sha256", verified.archive_sha256)
    })
  end

  defp force_builtin_seed_attrs(changeset, _ctx) do
    Ash.Changeset.force_change_attributes(changeset, %{
      builtin: true,
      signature_verified: false,
      signature: nil,
      signer_key_id: nil
    })
  end

  defp normalize_fields(changeset, _ctx) do
    vendor = normalize_lower(Ash.Changeset.get_attribute(changeset, :vendor_syntax))
    family = normalize_lower(Ash.Changeset.get_attribute(changeset, :syntax_family))
    egress = normalize_lower(Ash.Changeset.get_attribute(changeset, :egress_format) || "cli")
    sources = Ash.Changeset.get_attribute(changeset, :cue_sources) || %{}
    manifest = Ash.Changeset.get_attribute(changeset, :manifest) || %{}
    hash = compute_content_hash(sources, manifest)

    changeset
    |> Ash.Changeset.force_change_attribute(:vendor_syntax, vendor)
    |> Ash.Changeset.force_change_attribute(:syntax_family, family)
    |> Ash.Changeset.force_change_attribute(:egress_format, egress)
    |> Ash.Changeset.force_change_attribute(:content_hash, hash)
  end

  defp normalize_lower(val) when is_binary(val), do: val |> String.trim() |> String.downcase()
  defp normalize_lower(val), do: val

  defp validate_pack_fields(changeset, _ctx) do
    vendor = Ash.Changeset.get_attribute(changeset, :vendor_syntax)
    family = Ash.Changeset.get_attribute(changeset, :syntax_family)
    egress = Ash.Changeset.get_attribute(changeset, :egress_format)
    sources = Ash.Changeset.get_attribute(changeset, :cue_sources) || %{}
    version = Ash.Changeset.get_attribute(changeset, :version)

    cond do
      not valid_vendor_syntax?(vendor) ->
        {:error, field: :vendor_syntax, message: "invalid vendor_syntax '#{vendor}'"}

      family not in @supported_syntax_families ->
        {:error, field: :syntax_family, message: "unsupported syntax_family '#{family}'"}

      egress not in @supported_egress_formats ->
        {:error, field: :egress_format, message: "unsupported egress_format '#{egress}'"}

      not is_binary(version) or Version.parse(version) == :error ->
        {:error, field: :version, message: "version must be valid SemVer"}

      not is_map(sources) or not Map.has_key?(sources, "pack.cue") ->
        {:error, field: :cue_sources, message: "cue_sources must contain 'pack.cue'"}

      not valid_cue_sources?(sources) ->
        {:error,
         field: :cue_sources,
         message: "cue_sources keys must be safe relative .cue paths outside cue.mod/ and schema/"}

      true ->
        :ok
    end
  end

  defp validate_activation_provenance(changeset, _ctx) do
    record = changeset.data
    sources = record.cue_sources || %{}
    manifest = record.manifest || %{}
    expected_hash = compute_content_hash(sources, manifest)

    cond do
      record.builtin != true and record.signature_verified != true ->
        {:error,
         field: :signature_verified,
         message: "cannot activate CUE pack without verified signature or built-in provenance"}

      record.content_hash != expected_hash ->
        {:error,
         field: :content_hash,
         message: "cannot activate CUE pack whose content_hash does not match stored sources"}

      true ->
        :ok
    end
  end

  defp valid_cue_sources?(sources) do
    Enum.all?(sources, fn {k, v} ->
      is_binary(k) and is_binary(v) and PackManifest.safe_relative_path?(k) and
        String.ends_with?(k, ".cue") and not String.starts_with?(k, "cue.mod/") and
        not String.starts_with?(k, "schema/")
    end)
  end

  defp validate_with_cue_eval(changeset, ctx) do
    if changeset.valid? do
      sources = Ash.Changeset.get_attribute(changeset, :cue_sources) || %{}
      source_ctx = Map.get(ctx, :source_context) || %{}

      evaluator =
        Map.get(source_ctx, :cue_evaluator) || Map.get(ctx, :cue_evaluator) ||
          (&CueEvalPool.validate_pack/2)

      opts = [
        pack_id: Ash.Changeset.get_attribute(changeset, :pack_id) || "",
        version: Ash.Changeset.get_attribute(changeset, :version) || "",
        vendor_syntax: Ash.Changeset.get_attribute(changeset, :vendor_syntax),
        syntax_family: Ash.Changeset.get_attribute(changeset, :syntax_family),
        egress_format: Ash.Changeset.get_attribute(changeset, :egress_format) || "cli"
      ]

      bundle_opts =
        case Map.get(source_ctx, :cue_priv_dir) || Map.get(ctx, :cue_priv_dir) do
          nil -> []
          dir -> [cue_priv_dir: dir]
        end

      case evaluator.(bundle_files(sources, bundle_opts), opts) do
        {:ok, %{"valid" => true}} ->
          changeset

        {:ok, other} ->
          Ash.Changeset.add_error(
            changeset,
            field: :cue_sources,
            message: "CUE pack validation did not return valid=true: #{inspect(other)}"
          )

        {:error, reason} ->
          Ash.Changeset.add_error(
            changeset,
            field: :cue_sources,
            message: "CUE pack validation failed closed: #{inspect(reason)}"
          )
      end
    else
      changeset
    end
  end

  defp guard_seed_overwrite_and_invalidate_snapshots(changeset, _ctx) do
    Ash.Changeset.before_action(changeset, fn cs ->
      pack_id = Ash.Changeset.get_attribute(cs, :pack_id)
      version = Ash.Changeset.get_attribute(cs, :version)
      new_hash = Ash.Changeset.get_attribute(cs, :content_hash)

      existing =
        Repo.one(
          Ecto.Query.from(p in "ncm_cue_packs",
            where: p.pack_id == ^pack_id and p.version == ^version,
            select: %{id: p.id, builtin: p.builtin, content_hash: p.content_hash}
          ),
          prefix: "platform"
        )

      case existing do
        %{builtin: false} ->
          Ash.Changeset.add_error(
            cs,
            field: :pack_id,
            message: "cannot overwrite non-builtin CUE pack via built-in seeder"
          )

        %{id: id, content_hash: old_hash} when old_hash != new_hash ->
          Repo.delete_all(
            Ecto.Query.from(s in "ncm_device_ir_snapshots",
              where: s.cue_pack_id == ^id and s.cue_pack_version == ^version
            ),
            prefix: "platform"
          )

          cs

        _ ->
          cs
      end
    end)
  end

  defp deactivate_sibling_active_pack(changeset, _ctx) do
    Ash.Changeset.before_action(changeset, fn cs ->
      if Ash.Changeset.get_attribute(cs, :active) == true do
        vendor = Ash.Changeset.get_attribute(cs, :vendor_syntax)
        family = Ash.Changeset.get_attribute(cs, :syntax_family)
        current_id = cs.data.id

        base_query =
          Ecto.Query.from(p in "ncm_cue_packs",
            where: p.vendor_syntax == ^vendor and p.syntax_family == ^family and p.active == true
          )

        query =
          if is_binary(current_id) do
            Ecto.Query.where(base_query, [p], p.id != ^Ecto.UUID.dump!(current_id))
          else
            base_query
          end

        Repo.update_all(query, [set: [active: false]], prefix: "platform")
      end

      cs
    end)
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:read, :by_id, :active_for_vendor, :enabled], @view_check)
    action_with_permission([:create, :activate, :deactivate, :destroy], @manage_check)
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string, allow_nil?: false, public?: true
    attribute :pack_id, :string, allow_nil?: false, public?: true
    attribute :version, :string, allow_nil?: false, public?: true
    attribute :description, :string, allow_nil?: true, public?: true
    attribute :vendor_syntax, :string, allow_nil?: false, public?: true
    attribute :syntax_family, :string, allow_nil?: false, public?: true
    attribute :egress_format, :string, allow_nil?: false, default: "cli", public?: true
    attribute :cue_sources, :map, allow_nil?: false, default: %{}, public?: true
    attribute :manifest, :map, allow_nil?: false, default: %{}, public?: true
    attribute :content_hash, :string, allow_nil?: false, public?: true
    attribute :signature, :map, allow_nil?: true, public?: true
    attribute :signer_key_id, :string, allow_nil?: true, public?: true
    attribute :signature_verified, :boolean, allow_nil?: false, default: false, public?: true
    attribute :builtin, :boolean, allow_nil?: false, default: false, public?: true
    attribute :enabled, :boolean, allow_nil?: false, default: true, public?: true
    attribute :active, :boolean, allow_nil?: false, default: false, public?: true
    attribute :installed_by_actor_id, :uuid, allow_nil?: true, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_pack_version, [:pack_id, :version]
    identity :unique_name_version, [:name, :version]
  end
end
