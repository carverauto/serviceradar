defmodule ServiceRadarWebNG.Plugins.FirstPartyReleaseClient do
  @moduledoc """
  Shared transport for importing first-party artifacts from GitHub Releases,
  HTTPS indexes, and trusted OCI registries. Extracted from `FirstPartyImporter`
  (issue 3425) so both the Wasm plugin importer and the native add-on importer
  reuse one HTTP/OCI/cosign client instead of duplicating it.

  GitHub release listing and index decoding delegate to
  `ServiceRadarWebNG.Packages.RepoClient` so they route through
  `ServiceRadar.HTTP.EgressClient` in proxied deployments. The OCI / binary-asset
  download path (which needs manual redirect handling and registry bearer-token
  auth) stays here.

  Injection seams: `:first_party_plugin_import_http_client` (OCI + asset HTTP
  client, default `EgressClient`; also injected into `RepoClient` for GitHub API calls in
  tests), `:first_party_plugin_cosign_verifier` (default `CosignVerifier`),
  `:first_party_plugin_import_github_token` / `GITHUB_TOKEN`, and
  `:first_party_plugin_import` (`:repo_url`, `:registry_docker_config_json/file`).
  """

  alias Palisade.OutboundURLPolicy
  alias ServiceRadar.HTTP.EgressClient
  alias ServiceRadar.Plugins.RepoUrl
  alias ServiceRadarWebNG.Packages.RepoClient
  alias ServiceRadarWebNG.Plugins.CosignVerifier
  alias ServiceRadarWebNG.Plugins.ImportFailureMessages
  alias ServiceRadarWebNG.Plugins.Storage

  require Logger

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @github_host "github.com"
  @github_api_host "api.github.com"
  @default_repo_url "https://github.com/carverauto/serviceradar"
  @oci_registry "registry.carverauto.dev"
  # --- repo parsing -------------------------------------------------------------
  @github_asset_hosts [
    @github_host,
    @github_api_host,
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "github-releases.githubusercontent.com"
  ]
  @max_asset_redirects 5

  @doc "The trusted GitHub web host."
  def github_host, do: @github_host

  @doc "The default first-party repository URL."
  def default_repo_url, do: @default_repo_url

  def parse_repo_url(url) when is_binary(url) do
    # Parsing lives in `ServiceRadar.Plugins.RepoUrl` because `PluginRepository`
    # validates the same URLs at write time and core cannot depend on web-ng.
    # Two parsers would be two chances to disagree, and disagreeing in the
    # permissive direction means a repository row that saves cleanly and then
    # fails every import.
    case RepoUrl.parse(url) do
      {:ok, parsed} ->
        {:ok,
         %{
           provider: parsed.provider,
           repo_url: parsed.repo_url,
           api_base_url: "https://#{@github_api_host}",
           owner: parsed.owner,
           repo: parsed.repo,
           token: nil
         }}

      # --- release + asset fetch ----------------------------------------------------

      {:error, _reason} ->
        {:error, "GitHub repository URL must look like https://github.com/<owner>/<repo>"}
    end
  end

  def parse_repo_url(_url), do: {:error, "GitHub repository URL is required"}

  @doc """
  Binds a repository's access token to a parsed repo for this request.

  The token rides on the repo rather than being read from the environment so
  two private repositories can be reachable at once; the global
  `GITHUB_TOKEN` remains the fallback for the built-in source.
  """
  def with_token(repo, token) when is_map(repo), do: Map.put(repo, :token, token)

  def fetch_release(repo, tag) do
    %{owner: repo.owner, repo: repo.repo}
    |> RepoClient.fetch_release(tag, repo_client_opts(repo))
    |> tag_refused_host(RepoClient.github_api_host())
  end

  @doc """
  True when GitHub answered that the requested release catalog does not exist.

  Used by automatic sync to distinguish "this tag was never published" or
  "this private repository is invisible without a token" from retryable
  credential/transport failures. GitHub reports both cases as HTTP 404.
  """
  @spec missing_release?(term()) :: boolean()
  def missing_release?(reason) when is_binary(reason) do
    (String.contains?(reason, "Release tag ") and String.contains?(reason, " was not found")) or
      String.contains?(reason, "Repository or releases not found")
  end

  def missing_release?(_reason), do: false

  @doc """
  True when a discovery failure is a property of the published release rather
  than of the attempt, so every retry reports the same thing.

  Kept separate from `missing_release?/1`, which decides only whether discovery
  falls back to the recent-release feed: a release GitHub does serve but that
  publishes no catalog index asset must still surface as that repository's sync
  error instead of quietly importing a different release. Neither outcome
  changes when Oban tries again seconds later, so an unattended sync records the
  reason and leaves the next attempt to its scheduled successor.
  """
  @spec permanent_failure?(term()) :: boolean()
  def permanent_failure?(reason) when is_binary(reason) do
    missing_release?(reason) or
      (String.contains?(reason, "Release asset ") and String.contains?(reason, " was not found"))
  end

  def permanent_failure?({:release_index_unavailable, _release_tag, _asset_name, reason}), do: permanent_failure?(reason)

  def permanent_failure?(_reason), do: false

  # Sentinel release option in the Plugins settings UI meaning "every release
  # this repository publishes" (see @all_releases_tag in
  # Plugins.CatalogLive). It is not a GitHub tag, so the
  # unattended-sync fallback must not treat it as an unpublished deployed tag.
  # The catalog page never sends it as a release tag: Import All with this
  # option selected imports from the recent-release listing the page shows.
  @admin_all_releases_sentinel "__all_releases__"

  @doc """
  The Plugins settings UI "all releases" sentinel, which is never a GitHub tag.
  """
  @spec admin_all_releases_sentinel() :: String.t()
  def admin_all_releases_sentinel, do: @admin_all_releases_sentinel

  @doc """
  Discovers catalog entries for unattended sync.

  Prefers the exact deployed release tag when GitHub has that release.
  When that tag 404s -- unpublished VERSION, a sha-style demo rollout, or a
  private repository the process cannot see -- falls back to the recent-release
  feed. Errors from that feed are returned to the caller. The success triple
  reports which feed served the entries so callers do not re-filter a fallback
  feed by the tag that 404d.
  """
  @spec resolve_catalog(String.t() | nil, (String.t() -> {:ok, term()} | {:error, term()}), (-> {:ok, term()}
                                                                                                | {:error, term()})) ::
          {:ok, term(), :exact | :recent} | {:error, term()}
  def resolve_catalog(release_tag, exact_fun, recent_fun)
      when is_binary(release_tag) and release_tag != "" and is_function(exact_fun, 1) and is_function(recent_fun, 0) do
    case exact_fun.(release_tag) do
      {:ok, items} ->
        {:ok, items, :exact}

      {:error, reason} ->
        if missing_release?(reason) do
          Logger.warning(
            "Deployed GitHub release #{release_tag} is not available; falling back to recent releases",
            reason: inspect(reason, limit: 20, printable_limit: 500)
          )

          case recent_fun.() do
            {:ok, items} -> {:ok, items, :recent}
            {:error, _} = error -> error
          end
        else
          {:error, reason}
        end
    end
  end

  def resolve_catalog(_release_tag, _exact_fun, recent_fun) when is_function(recent_fun, 0) do
    case recent_fun.() do
      {:ok, items} -> {:ok, items, :recent}
      {:error, _} = error -> error
    end
  end

  def fetch_recent_releases(repo, limit) do
    %{owner: repo.owner, repo: repo.repo}
    |> RepoClient.fetch_recent_releases(limit, repo_client_opts(repo))
    |> tag_refused_host(RepoClient.github_api_host())
  end

  # Opts passed to RepoClient for GitHub release listing.
  # Uses the configured `:first_party_plugin_import_http_client` (EgressClient by
  # default) so tests can inject a mock while production routes through the proxy.
  defp repo_client_opts(repo) do
    client =
      Application.get_env(
        :serviceradar_web_ng,
        :first_party_plugin_import_http_client,
        EgressClient
      )

    [
      http_client: client,
      github_token: repo_token(repo) || configured_token()
    ]
  end

  def fetch_release_asset(release, asset_name) do
    assets = List.wrap(Map.get(release, "assets"))

    case Enum.find(assets, &(normalize_string(Map.get(&1, "name")) == asset_name)) do
      nil -> {:error, "Release asset #{asset_name} was not found"}
      asset -> {:ok, asset}
    end
  end

  def fetch_binary_asset(repo, asset) do
    api_url = normalize_string(Map.get(asset, "url"))
    browser_url = normalize_string(Map.get(asset, "browser_download_url"))

    if repo_token(repo) do
      # A private repository's `browser_download_url` returns 404 for a PAT:
      # private release assets are only reachable through the API endpoint, which
      # 302s to a short-lived pre-signed URL.
      with {:ok, url} <- require_value(api_url || browser_url, "Release asset API URL is missing"),
           {:ok, request_url} <- validate_provider_asset_url(repo, url) do
        case fetch_url_binary(repo, request_url, @max_asset_redirects, :api) do
          {:error, reason} = error ->
            maybe_fallback_binary_asset(repo, browser_url, request_url, :asset, reason, error)

          result ->
            result
        end
      end
    else
      {primary_url, primary_mode, fallback_url, fallback_mode} =
        if is_binary(browser_url) do
          {browser_url, :asset, api_url, :api}
        else
          {api_url, :api, nil, :asset}
        end

      with {:ok, url} <- require_value(primary_url, "Release asset URL is missing"),
           {:ok, request_url} <- validate_provider_asset_url(repo, url) do
        case fetch_url_binary(repo, request_url, @max_asset_redirects, primary_mode) do
          {:error, reason} = error ->
            maybe_fallback_binary_asset(repo, fallback_url, request_url, fallback_mode, reason, error)

          result ->
            result
        end
      end
    end
  end

  defp maybe_fallback_binary_asset(repo, fallback_url, primary_url, fallback_mode, reason, original_error) do
    if timeout_error?(reason) and is_binary(fallback_url) and fallback_url != primary_url do
      with {:ok, validated_fallback_url} <- validate_provider_asset_url(repo, fallback_url),
           {:ok, _body} = result <-
             fetch_url_binary(repo, validated_fallback_url, @max_asset_redirects, fallback_mode) do
        result
      else
        _ -> original_error
      end
    else
      original_error
    end
  end

  defp timeout_error?(:timeout), do: true
  defp timeout_error?(:connect_timeout), do: true
  defp timeout_error?(%Req.TransportError{reason: reason}), do: timeout_error?(reason)
  defp timeout_error?(_reason), do: false

  @doc """
  Collects catalog entries from every release in `releases` that publishes
  `asset_name`, isolating failures per release.

  `release_entries` reads one release's index and returns its entries. A
  release whose index cannot be read is reported in `failed_releases` as
  `%{release_tag:, asset_name:, reason:}`, with `reason` wrapped as
  `{:release_index_unavailable, release_tag, asset_name, inner}`, and the
  remaining releases are still listed: one unreadable release must not hide the
  others. `indexed_releases` counts the releases that were read. The result is
  `{:error, reason}` only when every indexed release failed, naming the first
  failure; a list in which no release publishes the asset is an empty success.
  """
  @spec collect_release_entries([map()], String.t(), (map() -> {:ok, [map()]} | {:error, term()})) ::
          {:ok, %{entries: [map()], indexed_releases: non_neg_integer(), failed_releases: [map()]}}
          | {:error, term()}
  def collect_release_entries(releases, asset_name, release_entries) when is_function(release_entries, 1) do
    initial = %{entries: [], indexed_releases: 0, failed_releases: []}

    summary =
      releases
      # --- OCI fetch ----------------------------------------------------------------
      |> Enum.filter(&(release_tag(&1) && release_asset_present?(&1, asset_name)))
      |> Enum.reduce(initial, fn release, acc ->
        case release_entries.(release) do
          {:ok, entries} ->
            %{acc | entries: acc.entries ++ entries, indexed_releases: acc.indexed_releases + 1}

          {:error, reason} ->
            %{acc | failed_releases: acc.failed_releases ++ [release_failure(release, asset_name, reason)]}
        end
      end)

    case summary do
      %{indexed_releases: 0, failed_releases: [first | _]} -> {:error, first.reason}
      summary -> {:ok, summary}
    end
  end

  defp release_failure(release, asset_name, reason) do
    tag = release_tag(release)
    wrapped = {:release_index_unavailable, tag, asset_name, reason}

    Logger.warning("GitHub release #{tag} index #{asset_name} could not be loaded; listing the other releases",
      reason: ImportFailureMessages.reason_to_text(wrapped)
    )

    %{release_tag: tag, asset_name: asset_name, reason: wrapped}
  end

  defp release_tag(release) when is_map(release), do: normalize_string(Map.get(release, "tag_name"))
  defp release_tag(_release), do: nil

  def release_asset_present?(release, asset_name) do
    release
    |> Map.get("assets")
    |> List.wrap()
    |> Enum.any?(&(normalize_string(Map.get(&1, "name")) == asset_name))
  end

  def decode_index(body) when is_binary(body) do
    RepoClient.decode_index(body)
  end

  def parse_oci_ref(ref) when is_binary(ref) do
    ref = String.trim(ref)

    cond do
      ref == "" ->
        {:error, :invalid_oci_ref}

      String.contains?(ref, "@") ->
        [name, digest] = String.split(ref, "@", parts: 2)
        parse_oci_name(name, digest)

      true ->
        case Regex.run(~r/^(.+):([^\/:]+)$/, ref) do
          [_full, name, tag] -> parse_oci_name(name, tag)
          _ -> {:error, :invalid_oci_ref}
        end
    end
  end

  def parse_oci_ref(_ref), do: {:error, :invalid_oci_ref}

  defp parse_oci_name(name, reference) do
    case String.split(name, "/", parts: 2) do
      [registry, repository] when registry != "" and repository != "" and reference != "" ->
        with :ok <- durable_registry_source("https://#{registry}/v2/#{repository}") do
          {:ok, %{registry: registry, repository: repository, reference: reference}}
        end

      _ ->
        {:error, :invalid_oci_ref}
    end
  end

  def validate_oci_registry(@oci_registry), do: :ok
  def validate_oci_registry(_registry), do: {:error, :untrusted_oci_registry}

  @doc """
  Validates an OCI registry host against an optional per-source trusted registry
  (defaulting to the built-in first-party registry).
  """
  def validate_oci_registry(registry, repo) when is_map(repo) do
    allowed = allowed_oci_registry(repo)

    if is_binary(registry) and registry == allowed do
      :ok
    else
      {:error, :untrusted_oci_registry}
    end
  end

  def allowed_oci_registry(%{oci_registry: registry}) when is_binary(registry) and registry != "",
    do: String.trim(registry)

  def allowed_oci_registry(_repo), do: @oci_registry

  @doc """
  The first-party plugin OCI registry host.

  Public so diagnostics (egress connectivity checks, import failure messages)
  name the exact host an operator must allow in the egress proxy ACL.
  """
  def oci_registry, do: @oci_registry

  def fetch_oci_manifest(repo, ref) do
    url = "https://#{ref.registry}/v2/#{ref.repository}/manifests/#{ref.reference}"
    headers = [{"accept", "application/vnd.oci.image.manifest.v1+json"} | asset_headers(repo, url)]

    with {:ok, request_url} <- validate_provider_asset_url(repo, url),
         {:ok, response} <- request_oci(repo, request_url, ref, headers: headers, decode_body: true) do
      case response do
        %Req.Response{status: 200, body: body} when is_map(body) ->
          {:ok, manifest_content(body), response_digest(response)}

        %Req.Response{status: status} ->
          {:error, {:oci_manifest_http_error, status}}
      end
    end
  end

  def fetch_oci_blob(repo, ref, digest, opts \\ []) do
    url = "https://#{ref.registry}/v2/#{ref.repository}/blobs/#{digest}"
    request_opts = Keyword.take(opts, [:max_bytes])

    with {:ok, request_url} <- validate_provider_asset_url(repo, url) do
      fetch_oci_blob_binary(repo, ref, request_url, @max_asset_redirects, request_opts)
    end
  end

  defp fetch_oci_blob_binary(_repo, _ref, _url, remaining_redirects, _request_opts) when remaining_redirects < 0 do
    {:error, "Plugin artifact download exceeded redirect limit"}
  end

  defp fetch_oci_blob_binary(repo, ref, url, remaining_redirects, request_opts) do
    case request_oci(
           repo,
           url,
           ref,
           [headers: asset_headers(repo, url), decode_body: false] ++ request_opts
         ) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: 200, body: body}} ->
        {:ok, IO.iodata_to_binary(body)}

      # --- HTTP + registry auth -----------------------------------------------------
      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
        with {:ok, redirect_url} <- redirect_location(url, response),
             {:ok, request_url} <- validate_provider_asset_url(repo, redirect_url) do
          # Always :asset from here: the pre-signed target must not receive the
          # Authorization header, and auth_host?/1 is what enforces that.
          do_fetch_url_binary(repo, request_url, remaining_redirects - 1, :asset, request_opts)
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:artifact_http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The manifest's layer descriptors, ignoring malformed entries."
  def manifest_layers(%{"layers" => layers}) when is_list(layers), do: Enum.filter(layers, &is_map/1)
  def manifest_layers(_manifest), do: []

  def find_layer(manifest, media_type) do
    layer =
      manifest
      |> manifest_layers()
      |> Enum.find(&(Map.get(&1, "mediaType") == media_type))

    case layer do
      %{"digest" => digest} when is_binary(digest) -> {:ok, layer}
      _ -> {:error, :oci_layer_missing}
    end
  end

  @doc "All layers matching `media_type` (native add-ons carry one tarball + one signature layer per arch)."
  def layers_by_media_type(manifest, media_type) do
    manifest
    |> manifest_layers()
    |> Enum.filter(&(Map.get(&1, "mediaType") == media_type))
  end

  defp manifest_content(%{"content" => %{} = content}), do: content
  defp manifest_content(%{} = manifest), do: manifest

  defp response_digest(response) do
    response
    |> Req.Response.get_header("docker-content-digest")
    |> List.first()
    |> normalize_string()
  end

  def request(url, opts) do
    with :ok <- durable_registry_source(url) do
      do_request(url, opts)
    end
  end

  defp do_request(url, opts) do
    request_opts =
      opts
      |> Keyword.put(:redirect, false)
      |> Keyword.merge(req_opts())

    {fetch, request_opts} =
      case http_client() do
        EgressClient ->
          {&EgressClient.fetch_body/2,
           request_opts
           |> Keyword.delete(:connect_options)
           |> Keyword.put(:connect_timeout, 5_000)}

        client ->
          {&client.get/2, request_opts}
      end

    result =
      if Keyword.get(opts, :decode_body, false) do
        EgressClient.fetch_json(url, Keyword.put(request_opts, :http_client, fetch))
      else
        fetch.(url, request_opts)
      end

    tag_refused_host(result, URI.parse(url).host)
  end

  # Redirects are followed hop by hop (`redirect: false`), so `url` is the host
  # the proxy actually refused -- a pre-signed asset host, not the registry.
  defp tag_refused_host({:error, reason}, host), do: {:error, ImportFailureMessages.with_refused_host(reason, host)}
  defp tag_refused_host(result, _host), do: result

  defp request_oci(repo, url, ref, opts) do
    case request(url, opts) do
      {:ok, %Req.Response{status: 401} = response} ->
        with {:ok, token} <- fetch_oci_bearer_token(repo, ref, response) do
          headers =
            opts
            |> Keyword.get(:headers, [])
            |> put_header("authorization", "Bearer #{token}")

          request(url, Keyword.put(opts, :headers, headers))
        end

      other ->
        other
    end
  end

  defp fetch_oci_bearer_token(repo, ref, response) do
    with {:ok, challenge} <- oci_bearer_challenge(response),
         {:ok, token_url} <- oci_token_url(repo, challenge, ref),
         headers = [{"accept", "application/json"} | registry_basic_auth_headers(ref.registry, repo)],
         {:ok, %Req.Response{status: 200, body: body}} <- request(token_url, headers: headers, decode_body: true),
         token when is_binary(token) and token != "" <- Map.get(body, "token") || Map.get(body, "access_token") do
      {:ok, token}
    else
      {:ok, %Req.Response{status: status}} -> {:error, {:oci_token_http_error, status}}
      nil -> {:error, :oci_token_missing}
      "" -> {:error, :oci_token_missing}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :oci_token_missing}
    end
  end

  defp oci_bearer_challenge(response) do
    response
    |> Req.Response.get_header("www-authenticate")
    |> List.wrap()
    |> Enum.find_value(fn header ->
      if String.starts_with?(String.downcase(header), "bearer ") do
        params =
          ~r/([A-Za-z_]+)="([^"]*)"/
          |> Regex.scan(header)
          |> Map.new(fn [_match, key, value] -> {String.downcase(key), value} end)

        {:ok, params}
      end
    end)
    |> case do
      {:ok, %{"realm" => _realm} = params} -> {:ok, params}
      _ -> {:error, :oci_auth_challenge_missing}
    end
  end

  defp oci_token_url(repo, %{"realm" => realm} = challenge, ref) do
    expected_registry = allowed_oci_registry(repo)

    params =
      challenge
      |> Map.take(["service", "scope"])
      |> Map.update("scope", "repository:#{ref.repository}:pull", fn
        "" -> "repository:#{ref.repository}:pull"
        scope -> scope
      end)
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

    case validate_url(realm) do
      {:ok, %URI{host: ^expected_registry} = uri} ->
        query =
          uri.query
          |> decode_query()
          |> Kernel.++(params)
          |> URI.encode_query()

        {:ok, URI.to_string(%{uri | query: query})}

      {:ok, _uri} ->
        {:error, :untrusted_oci_token_realm}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_query(nil), do: []
  defp decode_query(query), do: query |> URI.decode_query() |> Enum.to_list()

  defp registry_basic_auth_headers(registry, repo) do
    case registry_basic_auth(registry, repo) do
      {:ok, auth} -> [{"authorization", "Basic #{auth}"}]
      :error -> []
    end
  end

  defp registry_basic_auth(registry, repo) do
    :serviceradar_web_ng
    |> Application.get_env(:first_party_plugin_import, [])
    |> with_source_registry_config(repo)
    |> registry_docker_config_payload()
    |> decode_docker_auth(registry)
  end

  @doc """
  Applies a catalog source's registry Docker config to `config`. The JSON and
  file settings are one unit: when the source sets either, it replaces both.
  """
  def with_source_registry_config(config, source) when is_list(config) and is_map(source) do
    json = normalize_string(Map.get(source, :registry_docker_config_json))
    file = normalize_string(Map.get(source, :registry_docker_config_file))

    if json || file do
      config
      |> Keyword.put(:registry_docker_config_json, json)
      |> Keyword.put(:registry_docker_config_file, file)
    else
      config
    end
  end

  @sobelow_skip ["Traversal.FileModule"]
  defp registry_docker_config_payload(config) do
    cond do
      payload = Keyword.get(config, :registry_docker_config_json) ->
        payload

      path = Keyword.get(config, :registry_docker_config_file) ->
        case File.read(path) do
          {:ok, payload} -> payload
          {:error, _reason} -> nil
        end

      true ->
        nil
    end
  end

  defp decode_docker_auth(nil, _registry), do: :error

  defp decode_docker_auth(payload, registry) when is_binary(payload) do
    with {:ok, %{"auths" => auths}} when is_map(auths) <- Jason.decode(payload),
         {:ok, auth_config} <- find_registry_auth(auths, registry) do
      cond do
        auth = normalize_string(Map.get(auth_config, "auth")) ->
          {:ok, auth}

        username = normalize_string(Map.get(auth_config, "username")) ->
          password = normalize_string(Map.get(auth_config, "password")) || ""
          {:ok, Base.encode64("#{username}:#{password}")}

        true ->
          :error
      end
    else
      _ -> :error
    end
  end

  defp decode_docker_auth(_payload, _registry), do: :error

  defp find_registry_auth(auths, registry) do
    auths
    |> Enum.find_value(fn {key, value} ->
      if docker_auth_key_matches?(key, registry), do: {:ok, value}
    end)
    |> case do
      {:ok, %{} = auth_config} -> {:ok, auth_config}
      _ -> :error
    end
  end

  defp docker_auth_key_matches?(key, registry) do
    case URI.parse(key) do
      %URI{host: host} when is_binary(host) -> host == registry
      %URI{path: ^registry} -> true
      _ -> false
    end
  end

  defp put_header(headers, key, value) do
    normalized_key = String.downcase(key)

    headers
    |> Enum.reject(fn {existing_key, _value} -> String.downcase(to_string(existing_key)) == normalized_key end)
    |> then(&[{key, value} | &1])
  end

  def fetch_url_binary(repo, url), do: fetch_url_binary(repo, url, @max_asset_redirects, :asset)

  def fetch_url_binary(repo, url, remaining_redirects), do: fetch_url_binary(repo, url, remaining_redirects, :asset)

  def fetch_url_binary(_repo, _url, remaining_redirects, _mode) when remaining_redirects < 0 do
    {:error, "Plugin artifact download exceeded redirect limit"}
  end

  def fetch_url_binary(repo, url, remaining_redirects, mode),
    do: do_fetch_url_binary(repo, url, remaining_redirects, mode, [])

  defp do_fetch_url_binary(_repo, _url, remaining_redirects, _mode, _request_opts) when remaining_redirects < 0 do
    {:error, "Plugin artifact download exceeded redirect limit"}
  end

  defp do_fetch_url_binary(repo, url, remaining_redirects, mode, request_opts) do
    headers =
      case mode do
        :api -> asset_api_headers(repo)
        :asset -> asset_headers(repo, url)
      end

    case request(url, [headers: headers, decode_body: false] ++ request_opts) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: 200, body: body}} ->
        {:ok, IO.iodata_to_binary(body)}

      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
        with {:ok, redirect_url} <- redirect_location(url, response),
             {:ok, request_url} <- validate_provider_asset_url(repo, redirect_url) do
          do_fetch_url_binary(repo, request_url, remaining_redirects - 1, :asset, request_opts)
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:artifact_http_error, status}}

      {:error, reason} ->
        # --- URL validation -----------------------------------------------------------
        {:error, reason}
    end
  end

  defp redirect_location(request_url, response) do
    case Req.Response.get_header(response, "location") do
      [location | _] ->
        resolved =
          request_url
          |> URI.parse()
          |> URI.merge(location)
          |> URI.to_string()

        {:ok, resolved}

      _ ->
        {:error, :missing_redirect_location}
    end
  end

  defp http_client do
    Application.get_env(:serviceradar_web_ng, :first_party_plugin_import_http_client, EgressClient)
  end

  defp req_opts do
    [connect_options: [timeout: 5_000], receive_timeout: 10_000, redirect: false]
  end

  defp asset_headers(repo, url) do
    headers = [{"user-agent", "serviceradar"}]

    # Deliberately narrow. A release-asset download 302s to a pre-signed URL on
    # objects.githubusercontent.com that carries its own authorization;
    # forwarding the PAT there both breaks the request and discloses the token
    # to a host with no business seeing it. Covered by a test so this stays a
    # decision rather than an accident of the host list.
    if auth_host?(url) do
      headers ++ auth_headers(repo)
    else
      headers
    end
  end

  # Binary asset downloads through the API endpoint must ask for the bytes;
  # without this GitHub returns the asset's JSON metadata instead.
  defp asset_api_headers(repo) do
    [{"user-agent", "serviceradar"}, {"accept", "application/octet-stream"} | auth_headers(repo)]
  end

  defp auth_headers(repo) do
    case repo_token(repo) || configured_token() do
      nil -> []
      # --- cosign + digest + string utils ------------------------------------------
      token -> [{"authorization", "Bearer #{token}"}]
    end
  end

  defp repo_token(%{token: token}) when is_binary(token) and token != "", do: token
  defp repo_token(_repo), do: nil

  defp configured_token do
    Application.get_env(:serviceradar_web_ng, :first_party_plugin_import_github_token) ||
      System.get_env("GITHUB_TOKEN") ||
      System.get_env("GH_TOKEN")
  end

  defp auth_host?(url) do
    case URI.parse(url) do
      %URI{host: host} when host in [@github_host, @github_api_host] -> true
      _ -> false
    end
  end

  def validate_provider_api_url(_repo, url) do
    with {:ok, uri} <- validate_url(url),
         true <- uri.host == @github_api_host do
      {:ok, URI.to_string(uri)}
    else
      false -> {:error, "plugin import provider URL is not trusted"}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Fetches and decodes a catalog index JSON document from a validated HTTPS URL.

  Uses `OutboundURLPolicy.validate_https_public_url/1` on every hop and never
  forwards the optional bearer token across a redirect to a different host.
  """
  def fetch_https_index(url, opts \\ []) when is_binary(url) do
    token = normalize_string(Keyword.get(opts, :bearer_token))
    max_bytes = Keyword.fetch!(opts, :max_bytes)

    with {:ok, %URI{} = initial_uri} <- validate_https_index_url(url),
         {:ok, body} <-
           fetch_https_index_body(URI.to_string(initial_uri), initial_uri.host, token, max_bytes, @max_asset_redirects) do
      if byte_size(body) > max_bytes, do: {:error, :response_too_large}, else: decode_index(body)
    end
  end

  defp validate_https_index_url(url) do
    case OutboundURLPolicy.validate_https_public_url(String.trim(url)) do
      {:ok, %URI{scheme: "https"} = uri} -> {:ok, uri}
      {:error, _reason} = error -> error
      _ -> {:error, :disallowed_url}
    end
  end

  defp fetch_https_index_body(_url, _origin_host, _token, _max_bytes, remaining_redirects) when remaining_redirects < 0 do
    {:error, "Catalog index download exceeded redirect limit"}
  end

  defp fetch_https_index_body(url, origin_host, token, max_bytes, remaining_redirects) do
    headers = [{"user-agent", "serviceradar"}, {"accept", "application/json"}]

    headers =
      if is_binary(token) and URI.parse(url).host == origin_host do
        [{"authorization", "Bearer #{token}"} | headers]
      else
        headers
      end

    case request(url, headers: headers, decode_body: false, max_bytes: max_bytes) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        Jason.encode(body)

      {:ok, %Req.Response{status: 200, body: body}} ->
        {:ok, IO.iodata_to_binary(body)}

      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
        with {:ok, redirect_url} <- redirect_location(url, response),
             {:ok, %URI{} = next_uri} <- validate_https_index_url(redirect_url) do
          fetch_https_index_body(URI.to_string(next_uri), origin_host, token, max_bytes, remaining_redirects - 1)
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:catalog_index_http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def validate_provider_asset_url(repo, url) do
    allowed_hosts = Enum.uniq([allowed_oci_registry(repo), @oci_registry | @github_asset_hosts])

    with :ok <- durable_registry_source(url),
         {:ok, uri} <- validate_url(url),
         true <- uri.host in allowed_hosts do
      {:ok, URI.to_string(uri)}
    else
      false -> {:error, "plugin import asset URL is not trusted"}
      {:error, reason} -> {:error, reason}
    end
  end

  # Build artifacts have bounded retention and are never durable import sources.
  # Check transport URLs as well as parsed refs: callers can supply ref maps or
  # registry asset URLs directly, and redirects pass through the same boundary.
  defp durable_registry_source(url) do
    uri = url |> to_string() |> String.trim() |> URI.parse()
    host = uri.host |> to_string() |> String.downcase() |> String.trim_trailing(".")
    path = uri.path |> to_string() |> URI.decode() |> Path.expand("/")

    if host == @oci_registry and
         (path == "/v2/serviceradar-builds" or String.starts_with?(path, "/v2/serviceradar-builds/")) do
      {:error, :disposable_oci_source}
    else
      :ok
    end
  end

  def validate_url(url) do
    case URI.parse(String.trim(to_string(url))) do
      %URI{scheme: "https", host: host} = uri
      when host in [@oci_registry | @github_asset_hosts] ->
        {:ok, uri}

      _ ->
        case OutboundURLPolicy.validate_https_public_url(url) do
          {:ok, %URI{scheme: "https"} = uri} -> {:ok, uri}
          {:error, _reason} = error -> error
          _ -> {:error, :disallowed_url}
        end
    end
  end

  @doc """
  Verify the classic Cosign `.sig` signature of `ref` at `digest`.

  Fetches the `.sig` manifest itself (`<repository>:sha256-<hex>.sig`, the tag cosign
  reads) so the verifier can decide from the signature whether its transparency-log
  receipt is required. Returns the receipt status to store on the imported package.
  """
  def verify_cosign_signature(_repo, nil, _digest), do: {:error, :oci_ref_required}
  def verify_cosign_signature(_repo, _ref, nil), do: {:error, :oci_digest_required}

  def verify_cosign_signature(repo, ref, digest) do
    verifier = Application.get_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier, CosignVerifier)

    with {:ok, signature_manifest} <- fetch_signature_manifest(repo, ref, digest) do
      artifact =
        %{ref: ref, digest: digest, signature_manifest: signature_manifest}
        |> maybe_put_artifact_opt(:cosign_public_key, Map.get(repo, :cosign_public_key))
        |> maybe_put_artifact_opt(:cosign_public_key_file, Map.get(repo, :cosign_public_key_file))
        |> maybe_put_artifact_opt(:registry_docker_config_json, Map.get(repo, :registry_docker_config_json))
        |> maybe_put_artifact_opt(:registry_docker_config_file, Map.get(repo, :registry_docker_config_file))

      verifier.verify(artifact)
    end
  end

  defp maybe_put_artifact_opt(artifact, _key, nil), do: artifact
  defp maybe_put_artifact_opt(artifact, _key, ""), do: artifact
  defp maybe_put_artifact_opt(artifact, key, value), do: Map.put(artifact, key, value)

  defp fetch_signature_manifest(repo, ref, "sha256:" <> hex) do
    with {:ok, parsed} <- parse_oci_ref(ref) do
      case fetch_oci_manifest(repo, %{parsed | reference: "sha256-#{hex}.sig"}) do
        {:ok, manifest, _digest} -> {:ok, manifest}
        {:error, {:oci_manifest_http_error, 404}} -> {:error, :cosign_signature_missing}
        {:error, _reason} = error -> error
      end
    end
  end

  defp fetch_signature_manifest(_repo, _ref, _digest), do: {:error, :invalid_oci_digest}

  def verify_declared_digest(declared, actual) do
    case {normalize_digest(declared), normalize_digest(actual)} do
      {declared, actual} when declared in [nil, ""] or actual in [nil, ""] ->
        {:error, :oci_digest_required}

      {digest, digest} ->
        :ok

      {_declared, _actual} ->
        {:error, :oci_digest_mismatch}
    end
  end

  def digest_matches?(expected, payload) when is_binary(expected) and is_binary(payload) do
    case normalize_digest(expected) do
      digest when digest in [nil, ""] -> false
      digest -> digest == normalize_digest(Storage.sha256(payload))
    end
  end

  def digest_matches?(_expected, _payload), do: false

  def normalize_digest(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> String.replace_prefix("sha256:", "")
  end

  def normalize_digest(_value), do: nil

  def normalize_string(nil), do: nil

  def normalize_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  def normalize_string(value) when is_atom(value) or is_number(value), do: value |> to_string() |> normalize_string()
  def normalize_string(_value), do: nil

  def require_value(value, message) do
    case normalize_string(value) do
      nil -> {:error, message}
      present -> {:ok, present}
    end
  end
end
