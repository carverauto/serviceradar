defmodule ServiceRadarWebNG.Plugins.NativeAddonSync do
  @moduledoc """
  Authoritative import-or-reuse policy for first-party native add-ons.

  Both scheduled synchronization and authenticated admin imports delegate here so
  source ownership, artifact integrity, repair, and approval semantics cannot
  diverge between entry points.

  Same-version rebuild policy (GitHub #335): when a release re-wraps an already
  imported `addon_id` + `version` under a new OCI envelope, Import All takes the
  release's build through the same replace path as the per-row Replace button
  instead of failing with a source conflict — but only when the existing row
  carries complete provenance (both `source_oci_ref` and `source_oci_digest`).
  A coherent claim from an earlier release is superseded by the verified new
  build; a row with partial provenance (a nil ref, a digest that matches
  nothing) is not silently overwritten — it flows through a plain import so the
  core conflict guard still fires after verification. Either way the
  replacement bundle is fully verified (Cosign + sha256 + agent-release ed25519)
  before it can restage the row, review status is preserved the same way
  (denied/revoked stay; approved returns to staged unless the add-on is in
  `auto_approve_addon_ids` or an enabled, unpinned `track_latest_approved`
  profile's own capability ceiling covers the rebuild's request, in which case it
  is re-approved), and rows owned by another source type (`:upload`/`:github`)
  are never touched.
  """

  import Ash.Expr, only: [expr: 1]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.AddonProfile
  alias ServiceRadar.Plugins.AddonRequirements
  alias ServiceRadar.Plugins.LatestApprovedPluginPackage
  alias ServiceRadar.Plugins.NativeAddonArtifactMirror
  alias ServiceRadar.Plugins.RetiredNativeAddons
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Plugins.AddonFleet
  alias ServiceRadarWebNG.Plugins.NativeAddonImporter

  require Ash.Query

  @device_review_key "device_review_required"

  @type sync_result ::
          {:imported, AddonPackage.t()}
          | {:skipped, AddonPackage.t()}
          | {:error, term()}

  @status_key {__MODULE__, :last_sync_status}

  @spec get_status() :: map() | nil
  def get_status do
    :persistent_term.get(@status_key, nil)
  end

  @spec put_status(map()) :: :ok
  def put_status(status) when is_map(status) do
    :persistent_term.put(@status_key, status)
    :ok
  end

  @spec clear_status() :: :ok
  def clear_status do
    :persistent_term.erase(@status_key)
    :ok
  end

  @spec candidates([map()], keyword()) :: [map()]
  def candidates(addons, opts \\ []) when is_list(addons) do
    release_tag = Keyword.get(opts, :release_tag)
    addon_ids = Keyword.get(opts, :addon_ids, [])

    addons
    |> Enum.filter(&import_ready_candidate?/1)
    |> select_release(release_tag)
    |> Enum.filter(&selected_addon?(&1, addon_ids))
    |> dedupe_native_addon_versions()
  end

  @spec import_or_reuse(map(), keyword()) :: sync_result()
  def import_or_reuse(addon, opts \\ []) when is_map(addon) do
    case existing_package(addon.addon_id, addon.version, opts) do
      {:ok, nil} ->
        sync_import(addon, opts, nil)

      {:ok, %AddonPackage{} = package} ->
        case import_decision(package, addon, opts) do
          :skip ->
            {:skipped, package}

          :reuse ->
            with {:ok, package} <- refresh_release_provenance(package, addon),
                 {:ok, package} <- maybe_approve(package, opts) do
              {:skipped, package}
            end

          :replace ->
            sync_import(
              addon,
              opts
              |> Keyword.put(:existing_review_status, package.status)
              |> Keyword.put(:replace_existing, true)
              |> Keyword.put(:replaced_package, package),
              package.source_release_tag
            )

          :import ->
            sync_import(addon, Keyword.put(opts, :replaced_package, package), package.source_release_tag)

          {:conflict, reason} ->
            {:error, source_conflict(package, addon, reason)}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Pure import-or-reuse decision for one discovered add-on against its already
  imported package row.

  Returns `:skip` (an older release has identical verified content; keep the
  existing row without changing provenance or review state), `:reuse` (the row already reflects this
  exact build), `:replace` (same `addon_id` + `version` rebuilt under a new
  envelope with complete provenance on the existing row: restage the row onto
  the release's build), `:import` (a first-party row with partial provenance:
  run a plain import and let the core verifier decide — an unclaimed seeder
  placeholder heals, a genuinely mismatched claim still conflicts), or
  `{:conflict, reason}`: `:source_type_owned` (the row belongs to another
  source and must never be overwritten), `:older_release` (the row already
  comes from a newer release; importing would roll it back), or
  `:unknown_release_order` (the two release tags cannot be ordered, so the
  existing release is kept).

  Only first-party rows are replaceable. That subsumes the old
  unclaimed-placeholder carve-out (GitHub #4039): a seeder-created row carries
  no source identity and no verification, so it flows through `:import` and the
  core reconciler heals it (empty provenance can never disagree). A row with
  partial provenance — a nil ref next to a digest that matches nothing — keeps
  the conflict guard: the core fires it after verification rather than
  overwriting silently. And when both sides are coherent first-party claims for
  the same version, the newer release wins through the replace path (which
  restages the row for review) rather than failing the whole Import All
  (GitHub #335). An explicit `replace: true` (the per-row Replace button)
  takes the replace path only when release ordering permits it.
  """
  @spec import_decision(AddonPackage.t(), map(), keyword()) ::
          :skip | :reuse | :replace | :import | {:conflict, atom()}

  def import_decision(%AddonPackage{} = package, addon, opts) do
    order = release_order(package.source_release_tag, addon.release_tag)

    cond do
      source_type_owned?(package) ->
        {:conflict, :source_type_owned}

      order == :lt and verified_content_matches?(package, addon) ->
        :skip

      order == :lt ->
        {:conflict, :older_release}

      order == :unknown ->
        {:conflict, :unknown_release_order}

      reusable_package?(package, addon) ->
        :reuse

      replace_forced?(opts) ->
        :replace

      provenance_complete?(package) ->
        :replace

      true ->
        :import
    end
  end

  defp replace_forced?(opts), do: Keyword.get(opts, :replace, false) == true

  defp provenance_complete?(%AddonPackage{} = package) do
    present?(package.source_oci_ref) and present?(package.source_oci_digest)
  end

  defp present?(nil), do: false
  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  @doc """
  Orders an incoming release tag against the tag an imported row came from.

  Returns `:gt` when the incoming release is newer (or the row is a legacy row
  without a tag), `:eq` for the same tag, `:lt` when the row already comes from
  a newer release, and `:unknown` when the tags cannot be ordered. Release order
  is independent of blob identity: only `:gt` and `:eq` may touch the row.
  """
  @spec release_order(String.t() | nil, String.t() | nil) :: :gt | :eq | :lt | :unknown
  def release_order(nil, incoming) when is_binary(incoming), do: :gt
  def release_order(tag, tag) when is_binary(tag), do: :eq

  def release_order(existing, incoming) when is_binary(existing) and is_binary(incoming) do
    case AddonFleet.compare_versions(String.trim_leading(incoming, "v"), String.trim_leading(existing, "v")) do
      :incomparable -> :unknown
      order -> order
    end
  end

  def release_order(_existing, _incoming), do: :unknown

  defp refresh_release_provenance(package, addon) do
    case release_order(package.source_release_tag, addon.release_tag) do
      :gt ->
        package
        |> Ash.Changeset.for_update(
          :update,
          %{
            source_release_tag: addon.release_tag,
            source_oci_ref: addon.oci_ref,
            source_oci_digest: addon.oci_digest
          },
          actor: SystemActor.system(:native_addon_sync)
        )
        |> pin_release_tag(package.source_release_tag)
        |> Ash.update()

      :eq ->
        {:ok, package}

      order ->
        reason = if order == :lt, do: :older_release, else: :unknown_release_order
        {:error, source_conflict(package, addon, reason)}
    end
  end

  defp pin_release_tag(changeset, nil), do: Ash.Changeset.filter(changeset, expr(is_nil(source_release_tag)))

  defp pin_release_tag(changeset, tag), do: Ash.Changeset.filter(changeset, expr(source_release_tag == ^tag))

  @spec summary([map()], [{map(), sync_result()}]) :: map()
  def summary(discovered, results) do
    imported =
      Enum.count(results, fn {_addon, result} -> match?({:imported, _package}, result) end)

    skipped = Enum.count(results, fn {_addon, result} -> match?({:skipped, _package}, result) end)

    failed =
      results
      |> Enum.filter(fn {_addon, result} -> match?({:error, _reason}, result) end)
      |> Enum.map(fn {addon, {:error, reason}} ->
        %{
          addon_id: addon.addon_id,
          version: addon.version,
          release_tag: addon.release_tag,
          error: reason
        }
      end)

    %{
      discovered: length(discovered),
      import_ready: length(results),
      imported: imported,
      skipped: skipped,
      failed: failed
    }
  end

  defp existing_package(addon_id, version, opts) do
    read_opts = ash_read_opts(opts)

    AddonPackage
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(addon_id == ^addon_id and version == ^version)
    |> Ash.read_one(read_opts)
  end

  defp ash_read_opts(opts) do
    case {Keyword.get(opts, :scope), Keyword.get(opts, :actor)} do
      {scope, actor} when not is_nil(scope) and not is_nil(actor) -> [scope: scope, actor: actor]
      {scope, _actor} when not is_nil(scope) -> [scope: scope]
      {_scope, actor} when not is_nil(actor) -> [actor: actor]
      _ -> [actor: SystemActor.system(:native_addon_sync)]
    end
  end

  defp sync_import(addon, opts, expected_release_tag) do
    attrs =
      addon
      |> import_attrs()
      |> Map.put(:expected_source_release_tag, expected_release_tag)

    attrs =
      if Keyword.get(opts, :replace_existing, false) do
        Map.put(attrs, :replace_existing, true)
      else
        attrs
      end

    case NativeAddonImporter.import_with_disposition(attrs) do
      {:ok, package, :created} ->
        with {:ok, package} <- maybe_approve(package, opts) do
          {:imported, package}
        end

      {:ok, package, :repaired} ->
        with {:ok, package} <- maybe_approve_repaired(package, opts) do
          {:imported, package}
        end

      {:ok, package, :reused} ->
        if release_order(package.source_release_tag, addon.release_tag) == :lt do
          {:skipped, package}
        else
          with {:ok, package} <- refresh_release_provenance(package, addon) do
            {:skipped, package}
          end
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  @spec import_attrs(map()) :: map()
  def import_attrs(addon) when is_map(addon) do
    base = %{
      repo_url: Map.get(addon, :repo_url),
      release_tag: Map.get(addon, :release_tag),
      addon_id: Map.get(addon, :addon_id),
      version: Map.get(addon, :version)
    }

    if cached_release_and_entry_match?(addon) do
      base
      |> Map.put(:release, Map.get(addon, :release))
      |> Map.put(:index_entry, Map.get(addon, :index_entry))
    else
      base
    end
  end

  defp cached_release_and_entry_match?(addon) do
    release = Map.get(addon, :release)
    entry = Map.get(addon, :index_entry)

    is_map(release) and is_map(entry) and
      normalize_string(map_value(release, :tag_name)) ==
        normalize_string(Map.get(addon, :release_tag)) and
      normalize_string(map_value(entry, :addon_id)) ==
        normalize_string(Map.get(addon, :addon_id)) and
      normalize_string(map_value(entry, :version)) ==
        normalize_string(Map.get(addon, :version)) and
      normalize_source_ref(map_value(entry, :oci_ref)) ==
        normalize_source_ref(Map.get(addon, :oci_ref)) and
      normalize_source_digest(map_value(entry, :oci_digest)) ==
        normalize_source_digest(Map.get(addon, :oci_digest)) and
      normalize_source_digest(map_value(entry, :bundle_digest)) ==
        normalize_source_digest(Map.get(addon, :bundle_digest))
  end

  defp maybe_approve(%AddonPackage{addon_id: addon_id, status: :staged} = package, opts) do
    cond do
      addon_id in Keyword.get(opts, :auto_approve_addon_ids, []) and id_auto_approvable?(package) ->
        approve_package(package)

      tracking_profile_auto_approves?(package) ->
        approve_package(package)

      true ->
        {:ok, package}
    end
  end

  defp maybe_approve(%AddonPackage{} = package, _opts), do: {:ok, package}

  defp approve_package(package) do
    package
    |> Ash.Changeset.for_update(
      :approve,
      %{
        approved_capabilities: package.capabilities || [],
        approved_by: "system:native_addon_sync"
      },
      actor: SystemActor.system(:native_addon_sync)
    )
    |> Ash.update()
  end

  @doc """
  Pure auto-approval eligibility for a staged first-party build (GitHub #337).

  An operator who leaves an enabled profile on `track_latest_approved` (the
  default for verified first-party packages) has opted that add-on into
  automatic updates, so a newly imported build of the same `addon_id` can be
  approved without another click — but only when it asks for no capability the
  operator has not already reviewed. `ceiling` is one qualifying profile's
  capability ceiling. Historical package approvals and other profiles do not
  widen it; any expansion beyond that ceiling stays staged for human review.
  """
  @spec auto_approve_eligible?([String.t()] | nil, MapSet.t()) :: boolean()
  def auto_approve_eligible?(requested, %MapSet{} = ceiling) when is_list(requested) do
    MapSet.subset?(MapSet.new(requested), ceiling)
  end

  def auto_approve_eligible?(_requested, _ceiling), do: false

  # Fails closed: any lookup error means "do not auto-approve". Each profile
  # must independently cover the entire request; never union reviewed scopes.
  @doc false
  @spec tracking_profile_auto_approves?(AddonPackage.t()) :: boolean()
  def tracking_profile_auto_approves?(%AddonPackage{source_type: :first_party, addon_id: addon_id} = package) do
    not device_review_required?(package) and tracking_profile_covers?(addon_id, package)
  end

  def tracking_profile_auto_approves?(_package), do: false

  defp tracking_profile_covers?(addon_id, package) do
    AddonProfile
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      addon_id == ^addon_id and enabled == true and update_policy == :track_latest_approved and
        explicit_version_pin == false
    )
    |> Ash.read(actor: SystemActor.system(:native_addon_sync))
    |> case do
      {:ok, profiles} ->
        Enum.any?(profiles, fn profile ->
          auto_approve_eligible?(
            package.capabilities,
            MapSet.new(profile.capability_ceiling || [])
          ) and devices_previously_approved?(package, profile.addon_package_id)
        end)

      {:error, _reason} ->
        false
    end
  end

  # Tracking a profile authorizes newer builds, not wider device access: a
  # build may declare only devices the profile's current package declared
  # under an approval still in force. A rebuild restaged in place is no longer
  # approved, so it cannot vouch for its own devices.
  defp devices_previously_approved?(%AddonPackage{} = package, approved_package_id) do
    approved_requires =
      with id when not is_nil(id) <- approved_package_id,
           {:ok, %AddonPackage{status: :approved} = approved} <-
             Ash.get(AddonPackage, id, actor: SystemActor.system(:native_addon_sync)) do
        approved.requires
      else
        _ -> %{}
      end

    AddonRequirements.devices_within?(package.requires, approved_requires)
  end

  @doc """
  Whether approval by add-on ID may approve a staged build: it covers new
  builds, not wider device access, so the build may declare only devices the
  newest other approved package of the add-on declared, and none when there is
  no such package. A rebuild flagged for device review is never approvable.
  """
  @spec id_auto_approvable?(AddonPackage.t()) :: boolean()
  def id_auto_approvable?(%AddonPackage{} = package) do
    not device_review_required?(package) and devices_within_latest_approved?(package)
  end

  @doc """
  Whether a rebuild published in place under an existing package ID added a
  device to the revision it replaced, or to one that itself awaited such a
  review. Such a rebuild is reachable by every assignment of that package, so
  only an explicit approval may publish it.
  """
  @spec device_review_required?(AddonPackage.t()) :: boolean()
  def device_review_required?(%AddonPackage{source_metadata: %{} = metadata}),
    do: Map.get(metadata, @device_review_key) == true

  def device_review_required?(_package), do: false

  defp devices_within_latest_approved?(%AddonPackage{id: id, addon_id: addon_id} = package) do
    approved_requires =
      AddonPackage
      |> Ash.Query.for_read(:approved)
      |> Ash.Query.filter(addon_id == ^addon_id and id != ^id)
      |> Ash.read(actor: SystemActor.system(:native_addon_sync))
      |> case do
        {:ok, [_ | _] = approved} -> LatestApprovedPluginPackage.latest(approved).requires
        _ -> %{}
      end

    AddonRequirements.devices_within?(package.requires, approved_requires)
  end

  defp maybe_approve_repaired(%AddonPackage{} = package, opts) do
    case Keyword.get(opts, :existing_review_status) do
      :denied ->
        restore_denied(package)

      :revoked ->
        restore_revoked(package)

      _status ->
        with {:ok, package} <- flag_in_place_device_expansion(package, Keyword.get(opts, :replaced_package)) do
          maybe_approve(package, opts)
        end
    end
  end

  defp flag_in_place_device_expansion(%AddonPackage{} = package, %AddonPackage{} = replaced) do
    if (replaced.status != :approved and device_review_required?(replaced)) or
         not AddonRequirements.devices_within?(package.requires, replaced.requires) do
      package
      |> Ash.Changeset.for_update(
        :update,
        %{source_metadata: Map.put(package.source_metadata || %{}, @device_review_key, true)},
        actor: SystemActor.system(:native_addon_sync)
      )
      |> Ash.update()
    else
      {:ok, package}
    end
  end

  defp flag_in_place_device_expansion(package, _replaced), do: {:ok, package}

  defp restore_denied(%AddonPackage{} = package) do
    package
    |> Ash.Changeset.for_update(
      :deny,
      %{denied_reason: "Preserved after verified first-party package repair"},
      actor: SystemActor.system(:native_addon_sync)
    )
    |> Ash.update()
  end

  # Approval and revocation commit together, so no reader sees the repaired
  # package approved.
  defp restore_revoked(%AddonPackage{} = package) do
    actor = SystemActor.system(:native_addon_sync)

    Repo.transaction(fn ->
      with {:ok, approved} <-
             package
             |> Ash.Changeset.for_update(
               :approve,
               %{
                 approved_capabilities: package.capabilities || [],
                 approved_by: "system:native_addon_sync_review_restore"
               },
               actor: actor
             )
             |> Ash.update(),
           {:ok, revoked} <-
             approved
             |> Ash.Changeset.for_update(
               :revoke,
               %{denied_reason: "Preserved after verified first-party package repair"},
               actor: actor
             )
             |> Ash.update() do
        revoked
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  defp reusable_package?(%AddonPackage{} = package, addon) do
    source_matches?(package, addon) and verified_content_matches?(package, addon)
  end

  defp verified_content_matches?(%AddonPackage{} = package, addon) do
    package.source_type == :first_party and
      package.verification_status == "verified" and is_nil(package.verification_error) and
      source_bundle_digest_matches?(package, addon) and
      artifact_contract_matches?(
        package.addon_id,
        package.version,
        package.artifacts,
        addon.artifacts
      )
  end

  defp source_bundle_digest_matches?(%AddonPackage{source_metadata: metadata}, addon) when is_map(metadata) do
    with digest when is_binary(digest) <- normalize_digest(Map.get(metadata, "bundle_digest")),
         ^digest <- normalize_digest(addon.bundle_digest) do
      true
    else
      _ -> false
    end
  end

  defp source_bundle_digest_matches?(_package, _addon), do: false

  defp source_type_owned?(%AddonPackage{source_type: source_type}), do: source_type != :first_party

  # A row an in-cluster seeder created for a version it cannot verify (GitHub
  # #4039): first-party, never verified, carrying NO source identity at all.
  # It flows through the `:import` decision, and the core reconciler heals it
  # there (empty provenance can never disagree), so the verified build
  # overwrites the unverified announcement rather than conflicting with it.
  defp source_conflict(%AddonPackage{} = package, addon, reason) do
    {:native_addon_version_source_conflict,
     %{
       reason: reason,
       addon_id: addon.addon_id,
       version: addon.version,
       existing_source_type: package.source_type,
       existing_release_tag: package.source_release_tag,
       discovered_release_tag: addon.release_tag,
       existing_oci_ref: package.source_oci_ref,
       existing_oci_digest: package.source_oci_digest,
       discovered_oci_ref: addon.oci_ref,
       discovered_oci_digest: addon.oci_digest,
       existing_bundle_digest: package_bundle_digest(package),
       discovered_bundle_digest: normalize_digest(addon.bundle_digest)
     }}
  end

  defp package_bundle_digest(%AddonPackage{source_metadata: metadata}) when is_map(metadata) do
    normalize_digest(Map.get(metadata, "bundle_digest") || Map.get(metadata, :bundle_digest))
  end

  defp package_bundle_digest(_package), do: nil

  defp source_matches?(%AddonPackage{} = package, addon) do
    existing_ref = normalize_source_ref(package.source_oci_ref)
    existing_digest = normalize_source_digest(package.source_oci_digest)

    not is_nil(existing_ref) and not is_nil(existing_digest) and
      existing_ref == normalize_source_ref(addon.oci_ref) and
      existing_digest == normalize_source_digest(addon.oci_digest)
  end

  defp artifact_contract_matches?(addon_id, version, persisted, declared)
       when is_binary(addon_id) and is_binary(version) and is_map(persisted) and is_list(declared) and declared != [] do
    with {:ok, declared_contracts} <- declared_artifact_contracts(declared),
         {:ok, persisted_contracts} <-
           persisted_artifact_contracts(addon_id, version, persisted) do
      declared_platforms = declared_contracts |> Map.keys() |> MapSet.new()
      persisted_platforms = persisted_contracts |> Map.keys() |> MapSet.new()

      declared_platforms == persisted_platforms and
        Enum.all?(declared_contracts, fn {platform, declared_contract} ->
          persisted_contract_matches?(Map.get(persisted_contracts, platform), declared_contract)
        end)
    else
      _ -> false
    end
  end

  defp artifact_contract_matches?(_addon_id, _version, _persisted, _declared), do: false

  defp declared_artifact_contracts(artifacts) do
    Enum.reduce_while(artifacts, {:ok, %{}}, fn artifact, {:ok, contracts} ->
      with {:ok, platform} <- artifact_platform(artifact),
           false <- Map.has_key?(contracts, platform),
           sha256 when is_binary(sha256) <- normalize_sha256(map_value(artifact, :tarball_sha256)),
           tarball_digest when tarball_digest == "sha256:" <> sha256 <-
             normalize_digest(map_value(artifact, :tarball_digest)),
           signature_digest when is_binary(signature_digest) <-
             normalize_digest(map_value(artifact, :signature_digest)) do
        contract = %{sha256: sha256, signature_digest: signature_digest}
        {:cont, {:ok, Map.put(contracts, platform, contract)}}
      else
        _ -> {:halt, {:error, :invalid_declared_artifact_contract}}
      end
    end)
  end

  defp persisted_artifact_contracts(addon_id, version, artifacts) do
    Enum.reduce_while(artifacts, {:ok, %{}}, fn {platform_key, artifact}, {:ok, contracts} ->
      case persisted_artifact_contract(addon_id, version, platform_key, artifact) do
        {:ok, platform, contract} ->
          if Map.has_key?(contracts, platform) do
            {:halt, {:error, :duplicate_persisted_artifact_platform}}
          else
            {:cont, {:ok, Map.put(contracts, platform, contract)}}
          end

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp persisted_artifact_contract(addon_id, version, platform_key, artifact) when is_map(artifact) do
    platform = normalize_platform(platform_key)
    object_key = normalize_string(map_value(artifact, :object_key))
    sha256 = normalize_sha256(map_value(artifact, :sha256))
    signature = normalize_string(map_value(artifact, :signature))
    signature_digest_result = persisted_signature_digest(artifact)

    with platform when is_binary(platform) <- platform,
         object_key when is_binary(object_key) <- object_key,
         sha256 when is_binary(sha256) <- sha256,
         signature when is_binary(signature) <- signature,
         {:ok, signature_digest} <- signature_digest_result do
      [os, arch] = String.split(platform, "/", parts: 2)

      expected_object_key =
        NativeAddonArtifactMirror.object_key(addon_id, version, os, arch, sha256)

      if object_key == expected_object_key do
        {:ok, platform,
         %{
           sha256: sha256,
           signature_digest: signature_digest,
           canonical_signature_digest: digest(signature <> "\n")
         }}
      else
        {:error, :unexpected_persisted_artifact_object_key}
      end
    else
      _ -> {:error, :invalid_persisted_artifact_contract}
    end
  end

  defp persisted_artifact_contract(_addon_id, _version, _platform_key, _artifact),
    do: {:error, :invalid_persisted_artifact_contract}

  defp persisted_contract_matches?(
         %{
           sha256: sha256,
           signature_digest: persisted_signature_digest,
           canonical_signature_digest: canonical_signature_digest
         },
         %{sha256: sha256, signature_digest: declared_signature_digest}
       ) do
    canonical_signature_digest == declared_signature_digest and
      persisted_signature_digest in [nil, declared_signature_digest]
  end

  defp persisted_contract_matches?(_persisted, _declared), do: false

  defp persisted_signature_digest(artifact) do
    case normalize_string(map_value(artifact, :signature_digest)) do
      nil ->
        {:ok, nil}

      value ->
        case normalize_digest(value) do
          nil -> {:error, :invalid_signature_digest}
          digest -> {:ok, digest}
        end
    end
  end

  defp artifact_platform(artifact) when is_map(artifact) do
    with os when is_binary(os) <- normalize_platform_segment(map_value(artifact, :os)),
         arch when is_binary(arch) <- normalize_platform_segment(map_value(artifact, :arch)) do
      {:ok, "#{os}/#{arch}"}
    else
      _ -> {:error, :invalid_artifact_platform}
    end
  end

  defp artifact_platform(_artifact), do: {:error, :invalid_artifact_platform}

  defp normalize_platform(value) do
    case normalize_string(value) do
      value when is_binary(value) ->
        case String.split(value, "/", parts: 2) do
          [os, arch] ->
            with os when is_binary(os) <- normalize_platform_segment(os),
                 arch when is_binary(arch) <- normalize_platform_segment(arch) do
              "#{os}/#{arch}"
            else
              _ -> nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp normalize_platform_segment(value) do
    case normalize_string(value) do
      value when is_binary(value) ->
        value = String.downcase(value)
        if Regex.match?(~r/\A[a-z0-9][a-z0-9._-]*\z/, value), do: value

      _ ->
        nil
    end
  end

  defp normalize_sha256(value) do
    case normalize_string(value) do
      value when is_binary(value) ->
        value = String.downcase(value)

        if Regex.match?(~r/\A[0-9a-f]{64}\z/, value), do: value

      _ ->
        nil
    end
  end

  defp normalize_digest(value) do
    case normalize_source_digest(value) do
      "sha256:" <> sha256 = digest ->
        if normalize_sha256(sha256), do: digest

      _ ->
        nil
    end
  end

  defp normalize_source_ref(value), do: normalize_string(value)

  defp normalize_source_digest(value) do
    case normalize_string(value) do
      value when is_binary(value) -> String.downcase(value)
      _ -> nil
    end
  end

  defp normalize_string(nil), do: nil

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp normalize_string(value) when is_atom(value), do: value |> Atom.to_string() |> normalize_string()

  defp normalize_string(_value), do: nil

  defp map_value(map, key) when is_map(map) and is_atom(key) do
    Map.get(map, Atom.to_string(key)) || Map.get(map, key)
  end

  defp digest(value) do
    "sha256:" <> (:sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower))
  end

  defp import_ready_candidate?(addon) do
    Map.get(addon, :import_ready?) and not RetiredNativeAddons.retired?(addon.addon_id)
  end

  defp select_release(addons, release_tag) when is_binary(release_tag) and release_tag != "" do
    Enum.filter(addons, &(&1.release_tag == release_tag))
  end

  # Discovery is newest-first. An unattended sync treats the first import-ready
  # release as one authoritative set instead of filling missing add-ons from
  # historical indexes. Historical releases remain available through the exact
  # release-tag path above.
  defp select_release([%{release_tag: release_tag} | _] = addons, _release_tag) do
    Enum.filter(addons, &(&1.release_tag == release_tag))
  end

  defp select_release([], _release_tag), do: []

  defp selected_addon?(_addon, []), do: true
  defp selected_addon?(addon, addon_ids), do: addon.addon_id in addon_ids

  defp dedupe_native_addon_versions(addons) do
    addons
    |> Enum.reduce({MapSet.new(), []}, fn addon, {seen, acc} ->
      key = {addon.addon_id, addon.version}

      if MapSet.member?(seen, key) do
        {seen, acc}
      else
        {MapSet.put(seen, key), [addon | acc]}
      end
    end)
    |> elem(1)
    |> Enum.reverse()
  end
end
