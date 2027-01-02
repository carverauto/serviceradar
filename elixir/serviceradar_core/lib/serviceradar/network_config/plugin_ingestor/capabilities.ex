defmodule ServiceRadar.NetworkConfig.PluginIngestor.Capabilities do
  @moduledoc """
  Host-attested capability authorization and metadata-only payload sanitization
  for `ServiceRadar.NetworkConfig.PluginIngestor`.

  Canonical `serviceradar.ncm_config_batch.v1` batches require an approved
  `ServiceRadar.Plugins.PluginPackage` (resolved from `PluginResultProvenance`)
  whose effective capabilities include both `ncm-config-ingest:v1` and
  `artifact-staging:v1`. Legacy `running_config` payloads are confined to
  legacy OpenText NOM results (`plugin_id` absent or `"opentext-nom"`).
  """

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Observability.PluginResultProvenance
  alias ServiceRadar.Plugins.Manifest
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage

  @artifact_staging_capability "artifact-staging:v1"
  @legacy_nom_plugin_id "opentext-nom"
  @inline_body_rejected_key "_ncm_inline_body_rejected"
  @forbidden_body_keys ~w(
    body config config_body running_config runningConfig
    startup_config startupConfig raw_body raw_config
  )

  @doc "Verifies that the attested package for a canonical batch is approved with required NCM capabilities."
  @spec verify_canonical(map(), keyword()) :: :ok | {:error, term()}
  def verify_canonical(status, opts \\ []) do
    plugin_id = provenance_plugin_id(status)

    case Keyword.get(opts, :capability_checker) do
      checker when is_function(checker, 2) ->
        case checker.(plugin_id, status) do
          :ok -> :ok
          true -> :ok
          {:error, :ncm_config_capability_missing} -> {:error, :ncm_config_capability_missing}
          {:error, {:ncm_config_capability_check_failed, _}} = err -> err
          _ -> {:error, :ncm_config_capability_missing}
        end

      _ ->
        verify_attested_package(status, opts)
    end
  end

  @doc "Confines legacy `running_config` compatibility to pre-provenance or `opentext-nom` results."
  @spec verify_legacy_identity(map()) :: :ok | {:error, :ncm_config_capability_missing}
  def verify_legacy_identity(status) do
    case provenance_plugin_id(status) do
      nil -> :ok
      @legacy_nom_plugin_id -> :ok
      _other -> {:error, :ncm_config_capability_missing}
    end
  end

  @doc "Returns the host-attested `plugin_id` from `status.plugin_provenance`, or `nil`."
  @spec provenance_plugin_id(map() | term()) :: String.t() | nil
  def provenance_plugin_id(status) when is_map(status) do
    case PluginResultProvenance.from_status(status) do
      %{"plugin_id" => plugin_id} when is_binary(plugin_id) and plugin_id != "" -> plugin_id
      _ -> nil
    end
  end

  def provenance_plugin_id(_status), do: nil

  @doc """
  Strips any inline raw configuration body from NCM config plugin payloads
  before status persistence, preserving artifact references for cleanup and
  stamping `#{@inline_body_rejected_key}` so downstream ingest refuses the payload.
  """
  @spec sanitize_payload(term(), (map() -> boolean())) :: term()
  def sanitize_payload(payload, supports_fn) when is_list(payload) do
    Enum.map(payload, &sanitize_payload(&1, supports_fn))
  end

  def sanitize_payload(payload, supports_fn) when is_map(payload) do
    if supports_fn.(payload) do
      sanitize_ncm_map(payload)
    else
      payload
    end
  end

  def sanitize_payload(payload, _supports_fn), do: payload

  @doc "True when an NCM payload or entry carries a forbidden inline body or sanitization marker."
  @spec inline_body_present?(map()) :: boolean()
  def inline_body_present?(details) when is_map(details) do
    Map.get(details, @inline_body_rejected_key) == true or
      has_forbidden_key?(details) or
      list_has_inline_body?(Map.get(details, "entries")) or
      list_has_inline_body?(Map.get(details, "running_configs"))
  end

  def inline_body_present?(_), do: false

  defp verify_attested_package(status, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:network_config_plugin_ingestor))
    loader = Keyword.get(opts, :package_loader, &load_approved_package/2)

    with %{"plugin_id" => plugin_id} = provenance when is_binary(plugin_id) and plugin_id != "" <-
           PluginResultProvenance.from_status(status),
         {:ok, package} <- loader.(provenance, actor),
         true <- approved_package_matches?(package, provenance),
         true <- has_required_capabilities?(declared_capabilities(package)),
         true <- has_required_capabilities?(PluginPackage.effective_capabilities(package)) do
      :ok
    else
      {:error, {:ncm_config_capability_check_failed, _}} = transient ->
        transient

      {:error, reason} when reason != :ncm_config_capability_missing ->
        if not_found_error?(reason) do
          {:error, :ncm_config_capability_missing}
        else
          {:error, {:ncm_config_capability_check_failed, reason}}
        end

      _ ->
        {:error, :ncm_config_capability_missing}
    end
  end

  defp load_approved_package(%{"plugin_package_id" => pkg_id}, actor) when is_binary(pkg_id) do
    load_package_by_id(pkg_id, actor)
  end

  defp load_approved_package(%{"assignment_id" => assignment_id}, actor)
       when is_binary(assignment_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(assignment_id),
         {:ok, %PluginAssignment{} = assignment} <-
           lookup_resource(PluginAssignment, uuid, actor),
         pkg_id when is_binary(pkg_id) <- PluginAssignment.effective_package_id(assignment) do
      load_package_by_id(pkg_id, actor)
    else
      {:error, {:ncm_config_capability_check_failed, _}} = transient ->
        transient

      {:error, reason} when reason != :ncm_config_capability_missing ->
        if not_found_error?(reason) do
          {:error, :ncm_config_capability_missing}
        else
          {:error, {:ncm_config_capability_check_failed, reason}}
        end

      _ ->
        {:error, :ncm_config_capability_missing}
    end
  end

  defp load_approved_package(_provenance, _actor), do: {:error, :ncm_config_capability_missing}

  defp load_package_by_id(pkg_id, actor) do
    case Ecto.UUID.cast(pkg_id) do
      {:ok, uuid} -> lookup_resource(PluginPackage, uuid, actor)
      :error -> {:error, :ncm_config_capability_missing}
    end
  end

  defp lookup_resource(resource, uuid, actor) do
    case Ash.get(resource, uuid, actor: actor) do
      {:ok, record} ->
        {:ok, record}

      {:error, reason} ->
        if not_found_error?(reason) do
          {:error, :ncm_config_capability_missing}
        else
          {:error, {:ncm_config_capability_check_failed, reason}}
        end
    end
  end

  defp approved_package_matches?(%{} = package, provenance) do
    status = Map.get(package, :status) || Map.get(package, "status")
    pkg_plugin_id = Map.get(package, :plugin_id) || Map.get(package, "plugin_id")
    prov_hash = Map.get(provenance, "content_hash")
    pkg_hash = Map.get(package, :content_hash) || Map.get(package, "content_hash")

    hash_ok? =
      is_nil(prov_hash) or is_nil(pkg_hash) or pkg_hash == "" or prov_hash == pkg_hash

    status in [:approved, "approved"] and
      pkg_plugin_id == Map.get(provenance, "plugin_id") and
      hash_ok?
  end

  defp approved_package_matches?(_package, _provenance), do: false

  defp declared_capabilities(%{} = package) do
    manifest = Map.get(package, :manifest) || Map.get(package, "manifest") || %{}

    case Map.get(manifest, "capabilities") || Map.get(manifest, :capabilities) do
      caps when is_list(caps) -> caps
      _ -> []
    end
  end

  defp has_required_capabilities?(caps) when is_list(caps) do
    Manifest.ncm_config_ingest_capability() in caps and @artifact_staging_capability in caps
  end

  defp has_required_capabilities?(_caps), do: false

  defp not_found_error?(%NotFound{}), do: true
  defp not_found_error?(:not_found), do: true

  defp not_found_error?(%Invalid{errors: errors}) when is_list(errors) do
    errors != [] and Enum.all?(errors, &not_found_error?/1)
  end

  defp not_found_error?(%{errors: errors}) when is_list(errors) do
    errors != [] and Enum.all?(errors, &not_found_error?/1)
  end

  defp not_found_error?(_other), do: false

  defp sanitize_ncm_map(payload) do
    details_key =
      if Map.has_key?(payload, :details) and not Map.has_key?(payload, "details"),
        do: :details,
        else: "details"

    raw_details = Map.get(payload, details_key)

    case decode_details(raw_details) do
      {:ok, details, encoded?} ->
        case strip_inline_bodies(details) do
          {:changed, cleaned} ->
            marked = Map.put(cleaned, @inline_body_rejected_key, true)
            replacement = if encoded?, do: Jason.encode!(marked), else: marked
            Map.put(payload, details_key, replacement)

          :unchanged ->
            payload
        end

      :error ->
        payload
    end
  end

  defp decode_details(details) when is_map(details), do: {:ok, details, false}

  defp decode_details(details) when is_binary(details) do
    case Jason.decode(details) do
      {:ok, map} when is_map(map) -> {:ok, map, true}
      _ -> :error
    end
  end

  defp decode_details(_), do: :error

  defp strip_inline_bodies(details) when is_map(details) do
    {top_changed?, stripped_top} = drop_forbidden_keys(details)
    {entries_changed?, with_entries} = strip_entry_list(stripped_top, "entries")
    {legacy_changed?, with_legacy} = strip_entry_list(with_entries, "running_configs")

    if top_changed? or entries_changed? or legacy_changed? do
      {:changed, with_legacy}
    else
      :unchanged
    end
  end

  defp strip_entry_list(details, key) do
    case Map.get(details, key) do
      list when is_list(list) ->
        {cleaned, changed?} =
          Enum.map_reduce(list, false, fn
            entry, acc when is_map(entry) ->
              {entry_changed?, stripped} = drop_forbidden_keys(entry)
              {stripped, acc or entry_changed?}

            other, acc ->
              {other, acc}
          end)

        if changed?, do: {true, Map.put(details, key, cleaned)}, else: {false, details}

      _ ->
        {false, details}
    end
  end

  defp drop_forbidden_keys(map) do
    if has_forbidden_key?(map) do
      cleaned =
        Enum.reduce(@forbidden_body_keys, map, fn key, acc ->
          acc |> Map.delete(key) |> drop_atom_key(key)
        end)

      {true, cleaned}
    else
      {false, map}
    end
  end

  defp drop_atom_key(map, key_str) do
    atom_key = String.to_existing_atom(key_str)
    Map.delete(map, atom_key)
  rescue
    ArgumentError -> map
  end

  defp has_forbidden_key?(map) when is_map(map) do
    Enum.any?(@forbidden_body_keys, fn key ->
      val =
        case Map.fetch(map, key) do
          {:ok, v} -> v
          :error -> fetch_existing_atom_key(map, key)
        end

      not is_nil(val)
    end)
  end

  defp has_forbidden_key?(_), do: false

  defp fetch_existing_atom_key(map, key_str) do
    Map.get(map, String.to_existing_atom(key_str))
  rescue
    ArgumentError -> nil
  end

  defp list_has_inline_body?(list) when is_list(list) do
    Enum.any?(list, fn
      entry when is_map(entry) ->
        Map.get(entry, @inline_body_rejected_key) == true or has_forbidden_key?(entry)

      _ ->
        false
    end)
  end

  defp list_has_inline_body?(_), do: false
end
