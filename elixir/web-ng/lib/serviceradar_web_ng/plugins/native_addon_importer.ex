defmodule ServiceRadarWebNG.Plugins.NativeAddonImporter do
  @moduledoc """
  Imports a first-party native add-on from a trusted catalog into a staged
  `AddonPackage` (issue 3425, add-native-addon-build-signing §4.1). The web-ng
  counterpart to `FirstPartyImporter`: it owns transport + discovery trust (OCI +
  Cosign) and delegates per-arch artifact trust + persistence to the core
  `ServiceRadar.Plugins.NativeAddonImporter`.

  Flow: resolve the source and load its GitHub, OCI, or HTTPS index,
  find the entry, fetch + Cosign-verify the OCI manifest, then — since the index
  entry already carries each per-arch `tarball_digest`/`signature_digest` and the
  `bundle_digest` — assert those are layers of the Cosign-verified manifest and pull
  the blobs by digest (content-addressed). The bundle's `addon.yaml` +
  `config.schema.json` and the assembled per-arch artifacts go to
  `Core.import_entry/4`, which verifies each tarball's agent-release ed25519
  signature, mirrors it (`NativeAddonArtifactMirror`), and creates the staged
  `AddonPackage`. All HTTP/OCI/Cosign/URL transport is the shared
  `FirstPartyReleaseClient`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.DisplayContract
  alias ServiceRadar.Plugins.NativeAddonArtifactMirror
  alias ServiceRadar.Plugins.NativeAddonImporter, as: Core
  alias ServiceRadar.Plugins.RetiredNativeAddons
  alias ServiceRadar.YAMLDocument
  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient, as: Client

  require Logger

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @default_index_asset_name "serviceradar-native-addon-index.json"
  @oci_index_media_type "application/vnd.serviceradar.native-addon.index.v1+json"
  @default_recent_release_limit 10
  @max_bundle_bytes 64 * 1024 * 1024
  @max_index_bytes 4 * 1024 * 1024
  @max_artifact_bytes 256 * 1024 * 1024

  # An add-on manifest is a few kilobytes.
  @manifest_yaml_limits [max_heap_words: 8_000_000, timeout_ms: 15_000, max_decoded_bytes: 1_048_576]

  @spec list_recent_addons(map(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def list_recent_addons(attrs \\ %{}, limit \\ @default_recent_release_limit)

  def list_recent_addons(attrs, limit) when is_map(attrs) do
    with {:ok, summary} <- list_recent_addons_with_summary(attrs, limit) do
      {:ok, summary.addons}
    end
  end

  def list_recent_addons(_attrs, _limit), do: {:error, :invalid_attributes}

  @spec list_recent_addons_with_summary(map(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def list_recent_addons_with_summary(attrs \\ %{}, limit \\ @default_recent_release_limit)

  def list_recent_addons_with_summary(attrs, limit) when is_map(attrs) do
    case explicit_source(attrs) do
      {:ok, source} ->
        with {:ok, listing} <- list_source_listing(source, limit) do
          {:ok,
           Map.merge(listing, %{
             index_asset_name: source.index_asset_name || index_asset_name(attrs),
             repo_url: source.locator
           })}
        end

      :none ->
        index_name = index_asset_name(attrs)

        with {:ok, repo} <- import_repo(attrs) do
          primary = list_primary_listing(repo, index_name, limit, attrs)

          extras =
            if include_extra_sources?(attrs, repo.repo_url) do
              collect_extra_source_listings(limit)
            else
              %{listing: empty_listing(), succeeded: 0}
            end

          merge_primary_and_extras(primary, extras, repo, index_name)
        end

      {:error, _reason} = error ->
        error
    end
  end

  def list_recent_addons_with_summary(_attrs, _limit), do: {:error, :invalid_attributes}

  @doc """
  Returns the configured additional trusted native add-on catalog sources.

  Sources are configured via `:serviceradar_web_ng, :native_addon_import`
  (`:extra_sources` or `:extra_sources_file`) and support `:oci`, `:github`,
  and `:https` index locators with the same Cosign + agent-release trust model.
  """
  @spec configured_extra_sources() :: [map()]
  def configured_extra_sources do
    config = Application.get_env(:serviceradar_web_ng, :native_addon_import, [])
    inline = config |> Keyword.get(:extra_sources, []) |> List.wrap()
    from_file = read_extra_sources_file(Keyword.get(config, :extra_sources_file))

    sources =
      (inline ++ from_file)
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {raw, idx} ->
        case normalize_source(raw, idx) do
          {:ok, source} ->
            [source]

          {:error, reason} ->
            Logger.warning("Ignoring invalid native add-on catalog source ##{idx}", reason: inspect(reason))
            []
        end
      end)

    duplicates =
      sources
      |> Enum.frequencies_by(& &1.name)
      |> Enum.filter(fn {_name, count} -> count > 1 end)
      |> MapSet.new(fn {name, _count} -> name end)

    Enum.each(duplicates, fn name ->
      Logger.warning("Ignoring native add-on catalog sources sharing the name #{name}")
    end)

    Enum.reject(sources, &MapSet.member?(duplicates, &1.name))
  end

  @doc """
  Lists native add-ons from one normalized additional catalog source.
  """
  @spec list_source_addons(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_source_addons(source, opts \\ []) when is_map(source) do
    with {:ok, listing} <- list_source_listing(source, Keyword.get(opts, :limit, @default_recent_release_limit)) do
      {:ok, listing.addons}
    end
  end

  defp list_source_listing(source, limit) do
    with {:ok, source} <- ensure_normalized_source(source) do
      case source.type do
        :oci ->
          source |> list_oci_source_addons() |> single_index_listing()

        :https ->
          source |> list_https_source_addons() |> single_index_listing()

        :github ->
          list_github_source_addons(source, limit)
      end
    end
  end

  defp single_index_listing({:ok, addons}),
    do: {:ok, %{addons: addons, indexed_releases: 1, failed_releases: [], scanned_releases: 1}}

  defp single_index_listing({:error, _reason} = error), do: error

  defp empty_listing, do: %{addons: [], indexed_releases: 0, failed_releases: [], scanned_releases: 0}

  defp list_primary_listing(repo, index_name, limit, attrs) do
    with {:ok, releases} <- Client.fetch_recent_releases(repo, limit),
         {:ok, listing} <-
           Client.collect_release_entries(releases, index_name, &release_addons(repo, &1, attrs)) do
      {:ok,
       %{
         addons: Enum.reject(listing.entries, &RetiredNativeAddons.retired?(&1.addon_id)),
         indexed_releases: listing.indexed_releases,
         failed_releases: listing.failed_releases,
         scanned_releases: length(releases)
       }}
    end
  end

  defp merge_primary_and_extras({:ok, primary}, %{listing: extra}, repo, index_name) do
    {:ok, primary |> merge_listings(extra) |> Map.merge(%{index_asset_name: index_name, repo_url: repo.repo_url})}
  end

  defp merge_primary_and_extras({:error, _reason} = error, %{succeeded: 0}, _repo, _index_name), do: error

  defp merge_primary_and_extras({:error, reason}, extras, repo, index_name) do
    failure = %{
      release_tag: repo.repo_url,
      asset_name: index_name,
      reason: {:catalog_source_unavailable, repo.repo_url, reason}
    }

    merge_primary_and_extras({:ok, %{empty_listing() | failed_releases: [failure]}}, extras, repo, index_name)
  end

  defp merge_listings(left, right) do
    %{
      addons: left.addons ++ right.addons,
      indexed_releases: left.indexed_releases + right.indexed_releases,
      failed_releases: left.failed_releases ++ right.failed_releases,
      scanned_releases: left.scanned_releases + right.scanned_releases
    }
  end

  @doc """
  Lists native add-ons from one exact GitHub release.

  Automatic synchronization uses this path so the catalog is anchored to the
  immutable ServiceRadar release currently running, rather than depending on the
  ordering or completeness of GitHub's recent-release feed.
  """
  @spec list_release_addons(map(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_release_addons(attrs, release_tag) when is_map(attrs) do
    with {:ok, repo} <- import_repo(attrs),
         {:ok, release_tag} <-
           Client.require_value(release_tag, "Release tag is required"),
         {:ok, release} <- Client.fetch_release(repo, release_tag),
         {:ok, index} <- fetch_release_index(repo, release, attrs) do
      addons =
        index
        |> index_entries()
        |> Enum.map(&summarize_entry(repo, release, &1))
        |> Enum.reject(fn addon ->
          is_nil(addon) or RetiredNativeAddons.retired?(addon.addon_id)
        end)

      {:ok, addons}
    end
  end

  def list_release_addons(_attrs, _release_tag), do: {:error, :invalid_attributes}

  @doc """
  Discovers native add-ons for unattended sync.

  Uses `ServiceRadarWebNG.Plugins.FirstPartyReleaseClient.resolve_catalog/3`
  for feed selection. The returned filter tag is the requested tag on an exact
  hit and `nil` for recent releases, so callers do not re-filter fallback entries
  by the missing tag. The settings UI sentinel keeps an exact-only lookup; see
  `ServiceRadarWebNG.Plugins.FirstPartyReleaseClient.admin_all_releases_sentinel/0`.
  """
  @spec list_addons_for_sync(map(), keyword()) ::
          {:ok, [map()], String.t() | nil} | {:error, term()}
  def list_addons_for_sync(attrs, opts \\ [])

  def list_addons_for_sync(attrs, opts) when is_map(attrs) and is_list(opts) do
    limit = Keyword.get(opts, :limit, @default_recent_release_limit)
    release_tag = Keyword.get(opts, :release_tag)

    if release_tag == Client.admin_all_releases_sentinel() do
      with {:ok, addons} <- list_release_addons(attrs, release_tag) do
        {:ok, addons, release_tag}
      end
    else
      case Client.resolve_catalog(
             release_tag,
             fn tag -> list_release_addons(attrs, tag) end,
             fn -> list_recent_addons(attrs, limit) end
           ) do
        {:ok, addons, :exact} -> {:ok, addons, release_tag}
        {:ok, addons, :recent} -> {:ok, addons, nil}
        {:error, _} = error -> error
      end
    end
  end

  def list_addons_for_sync(_attrs, _opts), do: {:error, :invalid_attributes}

  @spec import(map()) :: {:ok, AddonPackage.t()} | {:error, term()}
  def import(attrs) when is_map(attrs) do
    with {:ok, package, _disposition} <- import_with_disposition(attrs) do
      {:ok, package}
    end
  end

  def import(_attrs), do: {:error, :invalid_attributes}

  @spec import_with_disposition(map()) ::
          {:ok, AddonPackage.t(), Core.import_disposition()} | {:error, term()}
  def import_with_disposition(attrs) when is_map(attrs) do
    with {:ok, repo} <- import_repo(attrs),
         {:ok, release_tag} <-
           Client.require_value(fetch_value(attrs, [:release_tag, "release_tag"]), "Release tag is required"),
         {:ok, requested_addon_id} <- optional_string(fetch_value(attrs, [:addon_id, "addon_id"])),
         {:ok, requested_version} <- optional_string(fetch_value(attrs, [:version, "version"])),
         {:ok, public_key} <- release_public_key(),
         {:ok, _release, entry} <-
           resolve_release_and_entry(
             repo,
             release_tag,
             requested_addon_id,
             requested_version,
             attrs
           ),
         :ok <- ensure_not_retired_entry(entry),
         {:ok, fetched} <- fetch_artifact(repo, entry),
         {:ok, manifest, config_schema, contracts} <- extract_manifest(fetched.bundle) do
      opts =
        put_expected_release_tag(
          [
            public_key: public_key,
            mirror: build_mirror(addon_id(manifest, entry), version(manifest, entry)),
            actor: SystemActor.system(:native_addon_importer),
            config_schema: config_schema,
            display_contracts: contracts.valid,
            display_contract_errors: contracts.errors,
            release_tag: release_tag,
            replace_existing: replace_existing?(attrs),
            transparency_receipt: fetched.transparency_receipt
          ],
          attrs
        )

      Core.import_entry_with_disposition(manifest, entry, fetched.artifacts, opts)
    end
  end

  def import_with_disposition(_attrs), do: {:error, :invalid_attributes}

  defp replace_existing?(attrs) do
    fetch_value(attrs, [:replace_existing, "replace_existing"]) in [true, "true"]
  end

  defp put_expected_release_tag(opts, attrs) do
    case Map.fetch(attrs, :expected_source_release_tag) do
      {:ok, tag} -> Keyword.put(opts, :expected_source_release_tag, tag)
      :error -> opts
    end
  end

  defp ensure_not_retired_entry(entry) do
    addon_id = entry_string(entry, "addon_id")

    if RetiredNativeAddons.retired?(addon_id) do
      {:error, {:retired_native_addon, addon_id, RetiredNativeAddons.reason(addon_id)}}
    else
      :ok
    end
  end

  # --- repo + index -------------------------------------------------------------

  defp import_repo(attrs) do
    case explicit_source(attrs) do
      {:ok, source} ->
        source_repo_context(source)

      :none ->
        repo_url = fetch_value(attrs, [:repo_url, "repo_url"]) || configured_repo_url()
        Client.parse_repo_url(repo_url)

      {:error, _reason} = error ->
        error
    end
  end

  defp include_extra_sources?(attrs, primary_repo_url) do
    case Map.get(attrs, :include_extra_sources, Map.get(attrs, "include_extra_sources")) do
      value when value in [false, "false"] -> false
      value when value in [true, "true"] -> true
      _ -> primary_repo_url == configured_repo_url()
    end
  end

  defp collect_extra_source_listings(limit) do
    Enum.reduce(configured_extra_sources(), %{listing: empty_listing(), succeeded: 0}, fn source, acc ->
      case list_source_listing(source, limit) do
        {:ok, listing} ->
          %{listing: merge_listings(acc.listing, listing), succeeded: acc.succeeded + 1}

        {:error, reason} ->
          failure = %{
            release_tag: source.name,
            asset_name: source.index_asset_name || source.locator,
            reason: {:catalog_source_unavailable, source.name, reason}
          }

          failed = %{empty_listing() | failed_releases: [failure], scanned_releases: 1}
          %{acc | listing: merge_listings(acc.listing, failed)}
      end
    end)
  end

  defp explicit_source(attrs) do
    if source_name = Client.normalize_string(fetch_value(attrs, [:source_name, "source_name"])) do
      case Enum.find(configured_extra_sources(), &(&1.name == source_name)) do
        nil -> {:error, {:unknown_catalog_source, source_name}}
        source -> {:ok, source}
      end
    else
      :none
    end
  end

  @sobelow_skip ["Traversal.FileModule"]
  defp read_extra_sources_file(path) when is_binary(path) and path != "" do
    with {:ok, raw} <- File.read(path),
         {:ok, list} when is_list(list) <- Jason.decode(raw) do
      list
    else
      _ -> []
    end
  end

  defp read_extra_sources_file(_path), do: []

  defp ensure_normalized_source(%{__normalized__: true} = source), do: {:ok, source}
  defp ensure_normalized_source(raw), do: normalize_source(raw, 1)

  defp normalize_source(raw, idx) when is_list(raw), do: raw |> Map.new() |> normalize_source(idx)

  defp normalize_source(raw, idx) when is_map(raw) do
    type = normalize_source_type(source_string(raw, [:type, "type"]))
    oci_ref = source_string(raw, [:oci_ref, "oci_ref"])
    repo_url = source_string(raw, [:repo_url, "repo_url"])
    index_url = source_string(raw, [:index_url, "index_url"])

    locator =
      case type do
        :oci -> oci_ref
        :github -> repo_url
        :https -> index_url
        nil -> nil
      end

    if type in [:oci, :github, :https] and is_binary(locator) do
      {:ok,
       %{
         __normalized__: true,
         name: source_string(raw, [:name, "name"]) || "extra-source-#{idx}",
         type: type,
         locator: locator,
         oci_ref: oci_ref,
         repo_url: repo_url,
         index_url: index_url,
         index_asset_name: source_string(raw, [:index_asset_name, "index_asset_name"]),
         oci_registry: source_string(raw, [:oci_registry, "oci_registry"]),
         cosign_public_key: source_string(raw, [:cosign_public_key, "cosign_public_key"]),
         cosign_public_key_file: source_string(raw, [:cosign_public_key_file, "cosign_public_key_file"]),
         registry_docker_config_json: resolve_docker_config_json(raw),
         registry_docker_config_file: source_string(raw, [:registry_docker_config_file, "registry_docker_config_file"]),
         token: resolve_source_token(raw)
       }}
    else
      {:error, :invalid_catalog_source}
    end
  end

  defp normalize_source(_raw, _idx), do: {:error, :invalid_catalog_source}

  defp normalize_source_type("oci"), do: :oci
  defp normalize_source_type("github"), do: :github
  defp normalize_source_type("https"), do: :https
  defp normalize_source_type(_type), do: nil

  defp source_string(map, keys) do
    case fetch_value(map, keys) do
      value when is_atom(value) and not is_nil(value) -> value |> Atom.to_string() |> Client.normalize_string()
      value -> Client.normalize_string(value)
    end
  end

  @sobelow_skip ["Traversal.FileModule"]
  defp resolve_source_token(raw) do
    cond do
      token = source_string(raw, [:token, "token"]) ->
        token

      env_name = source_string(raw, [:token_env, "token_env"]) ->
        env_name |> System.get_env() |> Client.normalize_string()

      file_path = source_string(raw, [:token_file, "token_file"]) ->
        case File.read(file_path) do
          {:ok, content} -> Client.normalize_string(content)
          {:error, _} -> nil
        end

      true ->
        nil
    end
  end

  defp resolve_docker_config_json(raw) do
    cond do
      payload = source_string(raw, [:registry_docker_config_json, "registry_docker_config_json"]) ->
        payload

      env_name = source_string(raw, [:registry_docker_config_env, "registry_docker_config_env"]) ->
        env_name |> System.get_env() |> Client.normalize_string()

      true ->
        nil
    end
  end

  defp source_repo_context(%{type: :github} = source) do
    with {:ok, repo} <- Client.parse_repo_url(source.repo_url) do
      {:ok,
       repo
       |> Client.with_token(source.token)
       |> apply_source_trust_opts(source)}
    end
  end

  defp source_repo_context(%{type: type} = source) when type in [:oci, :https] do
    {:ok,
     apply_source_trust_opts(%{provider: type, repo_url: source.locator, source: source, token: source.token}, source)}
  end

  defp apply_source_trust_opts(repo, source) do
    repo
    |> Map.put(:source_name, source.name)
    |> Map.put(:source, source)
    |> maybe_put_map(:oci_registry, source.oci_registry)
    |> maybe_put_map(:cosign_public_key, source.cosign_public_key)
    |> maybe_put_map(:cosign_public_key_file, source.cosign_public_key_file)
    |> maybe_put_map(:registry_docker_config_json, source.registry_docker_config_json)
    |> maybe_put_map(:registry_docker_config_file, source.registry_docker_config_file)
  end

  defp maybe_put_map(map, _key, nil), do: map
  defp maybe_put_map(map, _key, ""), do: map
  defp maybe_put_map(map, key, value), do: Map.put(map, key, value)

  defp list_oci_source_addons(source) do
    with {:ok, repo} <- source_repo_context(source),
         {:ok, index, release} <- fetch_oci_source_index(repo, source) do
      {:ok, summarize_index_addons(repo, release, index, source.name)}
    end
  end

  defp fetch_oci_source_index(repo, source) do
    with {:ok, ref} <- Client.parse_oci_ref(source.oci_ref),
         :ok <- Client.validate_oci_registry(ref.registry, repo),
         {:ok, manifest, manifest_digest} <- Client.fetch_oci_manifest(repo, ref),
         {:ok, _receipt} <- Client.verify_cosign_signature(repo, source.oci_ref, manifest_digest),
         {:ok, layer} <- Client.find_layer(manifest, @oci_index_media_type),
         layer_digests = manifest_layer_digests(manifest),
         {:ok, blob} <- fetch_layer_blob(repo, ref, Map.get(layer, "digest"), layer_digests, @max_index_bytes),
         {:ok, index} <- Client.decode_index(blob) do
      tag = Client.normalize_string(Map.get(index, "release_tag")) || ref.reference

      release = %{"tag_name" => tag, "html_url" => nil}
      {:ok, index, release}
    end
  end

  defp list_https_source_addons(source) do
    with {:ok, repo} <- source_repo_context(source),
         {:ok, index} <- fetch_https_index(source) do
      tag = Client.normalize_string(Map.get(index, "release_tag")) || source.name
      release = %{"tag_name" => tag, "html_url" => source.index_url}
      {:ok, summarize_index_addons(repo, release, index, source.name)}
    end
  end

  defp list_github_source_addons(source, limit) do
    attrs = maybe_put_map(%{}, :index_asset_name, source.index_asset_name)
    index_name = index_asset_name(attrs)

    with {:ok, repo} <- source_repo_context(source),
         {:ok, releases} <- Client.fetch_recent_releases(repo, limit),
         {:ok, listing} <-
           Client.collect_release_entries(releases, index_name, fn release ->
             with {:ok, index} <- fetch_release_index(repo, release, attrs) do
               {:ok, summarize_index_addons(repo, release, index, source.name)}
             end
           end) do
      {:ok,
       %{
         addons: listing.entries,
         indexed_releases: listing.indexed_releases,
         failed_releases: listing.failed_releases,
         scanned_releases: length(releases)
       }}
    end
  end

  defp fetch_https_index(source) do
    Client.fetch_https_index(source.index_url, bearer_token: source.token, max_bytes: @max_index_bytes)
  end

  defp summarize_index_addons(repo, release, index, source_name) do
    index
    |> index_entries()
    |> Enum.map(fn entry ->
      case summarize_entry(repo, release, entry) do
        nil -> nil
        summarized -> maybe_put_map(summarized, :source_name, source_name)
      end
    end)
    |> Enum.reject(fn addon ->
      is_nil(addon) or RetiredNativeAddons.retired?(addon.addon_id)
    end)
  end

  defp configured_repo_url do
    config = Application.get_env(:serviceradar_web_ng, :native_addon_import, [])
    Keyword.get(config, :repo_url, Client.default_repo_url())
  end

  defp index_asset_name(attrs) do
    fetch_value(attrs, [:index_asset_name, "index_asset_name"]) ||
      Keyword.get(
        Application.get_env(:serviceradar_web_ng, :native_addon_import, []),
        :index_asset_name,
        @default_index_asset_name
      )
  end

  defp fetch_release_index(repo, release, attrs) do
    with {:ok, asset} <- Client.fetch_release_asset(release, index_asset_name(attrs)),
         {:ok, body} <- Client.fetch_binary_asset(repo, asset) do
      Client.decode_index(body)
    end
  end

  defp release_addons(repo, release, attrs) do
    with {:ok, index} <- fetch_release_index(repo, release, attrs) do
      entries =
        index
        |> index_entries()
        |> Enum.map(&summarize_entry(repo, release, &1))
        |> Enum.reject(&is_nil/1)

      {:ok, entries}
    end
  end

  defp index_entries(index) when is_map(index) do
    index
    |> Map.get("addons", Map.get(index, :addons, []))
    |> List.wrap()
    |> Enum.filter(&is_map/1)
  end

  defp summarize_entry(repo, release, entry) do
    addon_id = entry_string(entry, "addon_id")
    version = entry_string(entry, "version")

    if addon_id in [nil, ""] or version in [nil, ""] do
      nil
    else
      %{
        addon_id: addon_id,
        name: entry_string(entry, "name") || addon_id,
        version: version,
        release_tag: Client.normalize_string(Map.get(release, "tag_name")),
        release_url: Client.normalize_string(Map.get(release, "html_url")),
        repo_url: repo.repo_url,
        oci_ref: entry_string(entry, "oci_ref"),
        oci_digest: entry_string(entry, "oci_digest"),
        bundle_digest: entry_string(entry, "bundle_digest"),
        artifacts: List.wrap(entry_value(entry, "artifacts")),
        import_ready?: import_ready_entry?(entry),
        release: release_metadata(release),
        index_entry: entry
      }
    end
  end

  defp release_metadata(release) when is_map(release) do
    Map.take(release, ["id", "tag_name", "name", "html_url", "published_at"])
  end

  @doc false
  def resolve_release_and_entry(repo, release_tag, requested_addon_id, requested_version, attrs) do
    release = fetch_value(attrs, [:release, "release"])
    entry = fetch_value(attrs, [:index_entry, "index_entry"])

    if cached_release_and_entry_match?(
         release,
         entry,
         release_tag,
         requested_addon_id,
         requested_version,
         attrs
       ) do
      {:ok, release, entry}
    else
      case Map.get(repo, :provider) do
        :oci ->
          with {:ok, index, fetched_release} <- fetch_oci_source_index(repo, repo.source),
               {:ok, found} <- find_entry(index, requested_addon_id, requested_version) do
            {:ok, fetched_release, found}
          end

        :https ->
          with {:ok, index} <- fetch_https_index(repo.source),
               {:ok, found} <- find_entry(index, requested_addon_id, requested_version) do
            tag = Client.normalize_string(Map.get(index, "release_tag")) || release_tag
            {:ok, %{"tag_name" => tag, "html_url" => repo.source.index_url}, found}
          end

        _ ->
          with {:ok, release} <- Client.fetch_release(repo, release_tag),
               {:ok, index} <- fetch_release_index(repo, release, attrs),
               {:ok, entry} <- find_entry(index, requested_addon_id, requested_version) do
            {:ok, release, entry}
          end
      end
    end
  end

  defp cached_release_and_entry_match?(release, entry, release_tag, requested_addon_id, requested_version, attrs)
       when is_map(release) and is_map(entry) do
    Client.normalize_string(Map.get(release, "tag_name")) == release_tag and
      entry_matches?(entry, requested_addon_id, requested_version) and
      optional_attr_matches_entry?(attrs, [:oci_ref, "oci_ref"], entry, "oci_ref") and
      optional_attr_matches_entry?(attrs, [:oci_digest, "oci_digest"], entry, "oci_digest") and
      optional_attr_matches_entry?(attrs, [:bundle_digest, "bundle_digest"], entry, "bundle_digest")
  end

  defp cached_release_and_entry_match?(_release, _entry, _release_tag, _requested_addon_id, _requested_version, _attrs),
    do: false

  defp entry_matches?(entry, addon_id, version) do
    (is_nil(addon_id) or entry_string(entry, "addon_id") == addon_id) and
      (is_nil(version) or entry_string(entry, "version") == version)
  end

  defp optional_attr_matches_entry?(attrs, keys, entry, entry_key) do
    case Client.normalize_string(fetch_value(attrs, keys)) do
      nil -> true
      value -> value == entry_string(entry, entry_key)
    end
  end

  defp import_ready_entry?(entry) do
    entry_string(entry, "oci_ref") not in [nil, ""] and
      entry_string(entry, "oci_digest") not in [nil, ""] and
      entry_string(entry, "bundle_digest") not in [nil, ""] and
      List.wrap(entry_value(entry, "artifacts")) != []
  end

  defp find_entry(index, nil, nil) do
    case index_entries(index) do
      [entry] -> {:ok, entry}
      [] -> {:error, :addon_not_found}
      _entries -> {:error, :addon_selection_required}
    end
  end

  defp find_entry(index, addon_id, version) do
    entry =
      Enum.find(index_entries(index), fn entry ->
        (is_nil(addon_id) or entry_string(entry, "addon_id") == addon_id) and
          (is_nil(version) or entry_string(entry, "version") == version)
      end)

    case entry do
      nil -> {:error, :addon_not_found}
      entry -> {:ok, entry}
    end
  end

  # --- OCI fetch (bundle + per-arch artifacts, bound to the cosign-verified manifest) ---

  defp fetch_artifact(repo, entry) do
    with {:ok, ref} <- Client.parse_oci_ref(entry_string(entry, "oci_ref")),
         :ok <- Client.validate_oci_registry(ref.registry, repo),
         {:ok, manifest, manifest_digest} <- Client.fetch_oci_manifest(repo, ref),
         :ok <- Client.verify_declared_digest(entry_string(entry, "oci_digest"), manifest_digest),
         {:ok, receipt} <- Client.verify_cosign_signature(repo, entry_string(entry, "oci_ref"), manifest_digest),
         layer_digests = manifest_layer_digests(manifest),
         {:ok, bundle} <-
           fetch_layer_blob(repo, ref, entry_string(entry, "bundle_digest"), layer_digests, @max_bundle_bytes),
         {:ok, artifacts} <- fetch_per_arch_artifacts(repo, ref, entry, layer_digests) do
      {:ok, %{bundle: bundle, artifacts: artifacts, oci_digest: manifest_digest, transparency_receipt: receipt}}
    end
  end

  defp manifest_layer_digests(manifest) do
    manifest
    |> Client.manifest_layers()
    |> Enum.map(&Map.get(&1, "digest"))
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  # Fetch a blob by digest only after asserting it is a layer of the cosign-verified
  # manifest, so a tampered index can't point the agent at an unsigned blob.
  defp fetch_layer_blob(repo, ref, digest, layer_digests, max_bytes) do
    cond do
      digest in [nil, ""] ->
        {:error, :artifact_reference_required}

      not MapSet.member?(layer_digests, digest) ->
        {:error, {:digest_not_in_manifest, digest}}

      true ->
        case Client.fetch_oci_blob(repo, ref, digest, max_bytes: max_bytes) do
          {:ok, blob} when byte_size(blob) > max_bytes ->
            {:error, :artifact_too_large}

          {:ok, blob} ->
            # Manifest membership only proves the *declared* layer set; re-hash the
            # returned bytes against the digest so a tampering/buggy registry can't
            # swap the content. The per-arch tarball is also covered by the core's
            # sha256 + ed25519, but the bundle (addon.yaml/config.schema.json) is
            # otherwise unsigned, so this is its only byte-level integrity gate.
            if Client.digest_matches?(digest, blob) do
              {:ok, blob}
            else
              {:error, {:blob_digest_mismatch, digest}}
            end

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp fetch_per_arch_artifacts(repo, ref, entry, layer_digests) do
    artifacts = List.wrap(entry_value(entry, "artifacts"))

    if artifacts == [] do
      {:error, :artifact_reference_required}
    else
      artifacts
      |> Enum.reduce_while({:ok, []}, fn artifact, {:ok, acc} ->
        case fetch_one_artifact(repo, ref, artifact, layer_digests) do
          {:ok, fetched} -> {:cont, {:ok, [fetched | acc]}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, fetched} -> {:ok, Enum.reverse(fetched)}
        error -> error
      end
    end
  end

  defp fetch_one_artifact(repo, ref, artifact, layer_digests) when is_map(artifact) do
    os = entry_string(artifact, "os")
    arch = entry_string(artifact, "arch")
    signature_digest = entry_string(artifact, "signature_digest")

    with true <- is_binary(os) and is_binary(arch) and os != "" and arch != "",
         {:ok, tarball} <-
           fetch_layer_blob(repo, ref, entry_string(artifact, "tarball_digest"), layer_digests, @max_artifact_bytes),
         {:ok, sig_blob} <-
           fetch_layer_blob(repo, ref, signature_digest, layer_digests, @max_artifact_bytes),
         signature when is_binary(signature) <- Client.normalize_string(sig_blob),
         sha256 when is_binary(sha256) <- entry_string(artifact, "tarball_sha256") do
      {:ok,
       %{
         os: os,
         arch: arch,
         tarball: tarball,
         signature: signature,
         signature_digest: signature_digest,
         sha256: sha256
       }}
    else
      false -> {:error, :invalid_artifact_platform}
      nil -> {:error, :invalid_artifact_metadata}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_one_artifact(_repo, _ref, _artifact, _layer_digests), do: {:error, :invalid_artifact_metadata}

  # --- bundle manifest extraction ----------------------------------------------

  defp extract_manifest(bundle) when is_binary(bundle) do
    with {:ok, files} <- extract_bundle(bundle),
         {:ok, addon_yaml} <- fetch_bundle_file(files, "addon.yaml"),
         {:ok, manifest} <- parse_yaml(addon_yaml) do
      {:ok, manifest, optional_bundle_json(files, "config.schema.json"), extract_display_contracts(files)}
    end
  end

  # `normalize_zip_name/1` flattens bundle entries to their basename, so a
  # contract shipped at `display/dns_activity.display.json` arrives here as
  # `dns_activity.display.json`. Match on the suffix rather than the directory.
  #
  # Validation happens here, at import, so a stored contract is always known-good
  # data; a contract this release refuses is dropped and reported rather than
  # failing the whole signed add-on over a UI file (`DisplayContract.partition/1`).
  defp extract_display_contracts(files) do
    {valid, errors} =
      files
      |> Enum.filter(fn {name, payload} ->
        is_binary(name) and is_binary(payload) and String.ends_with?(name, ".display.json")
      end)
      |> Map.new()
      |> DisplayContract.partition()

    %{valid: valid, errors: errors}
  end

  @sobelow_skip ["Traversal.FileModule"]
  defp extract_bundle(bundle) do
    path = Path.join(System.tmp_dir!(), "sr-addon-bundle-#{System.unique_integer([:positive])}.zip")

    try do
      File.write!(path, bundle)

      case :zip.extract(String.to_charlist(path), [:memory]) do
        {:ok, files} -> {:ok, Map.new(files, fn {name, payload} -> {normalize_zip_name(name), payload} end)}
        {:error, reason} -> {:error, {:invalid_bundle, reason}}
      end
    after
      File.rm(path)
    end
  end

  defp normalize_zip_name(name) when is_list(name), do: name |> to_string() |> normalize_zip_name()
  defp normalize_zip_name(name) when is_binary(name), do: name |> String.trim_leading("/") |> Path.basename()
  defp normalize_zip_name(_name), do: ""

  defp fetch_bundle_file(files, name) do
    case Map.fetch(files, name) do
      {:ok, payload} when is_binary(payload) -> {:ok, payload}
      _ -> {:error, {:bundle_missing, name}}
    end
  end

  defp parse_yaml(yaml) do
    case YAMLDocument.decode(yaml, @manifest_yaml_limits) do
      {:ok, %{} = map} -> {:ok, map}
      {:ok, _other} -> {:error, :invalid_addon_manifest}
      {:error, _reason} -> {:error, :invalid_addon_manifest}
    end
  end

  defp optional_bundle_json(files, name) do
    case Map.get(files, name) do
      payload when is_binary(payload) ->
        case Jason.decode(payload) do
          {:ok, %{} = map} -> map
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  # --- helpers ------------------------------------------------------------------

  defp release_public_key do
    raw =
      Application.get_env(:serviceradar_web_ng, :native_addon_release_public_key) ||
        System.get_env("SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY")

    with value when is_binary(value) and value != "" <- raw,
         {:ok, key} when byte_size(key) == 32 <- Core.decode_key_or_signature(String.trim(value)) do
      {:ok, key}
    else
      _ -> {:error, :release_public_key_unavailable}
    end
  end

  # The datasvc object-store upload is injectable so the importer is testable
  # without a gRPC channel; production leaves `:native_addon_artifact_upload` unset
  # and the mirror falls back to its default upload.
  defp build_mirror(addon_id, version) do
    opts =
      case Application.get_env(:serviceradar_web_ng, :native_addon_artifact_upload) do
        upload when is_function(upload, 3) -> [upload_object: upload]
        _ -> []
      end

    NativeAddonArtifactMirror.mirror_fun(addon_id, version, opts)
  end

  defp addon_id(manifest, entry), do: Client.normalize_string(Map.get(manifest, "id")) || entry_string(entry, "addon_id")

  defp version(manifest, entry),
    do: Client.normalize_string(Map.get(manifest, "version")) || entry_string(entry, "version")

  defp fetch_value(attrs, keys), do: Enum.find_value(keys, &Map.get(attrs, &1))

  defp optional_string(nil), do: {:ok, nil}
  defp optional_string(""), do: {:ok, nil}

  defp optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp optional_string(_value), do: {:error, :invalid_selection}

  defp entry_string(entry, key), do: Client.normalize_string(entry_value(entry, key))

  defp entry_value(entry, key) when is_map(entry), do: Map.get(entry, key)
  defp entry_value(_entry, _key), do: nil
end
