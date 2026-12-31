defmodule ServiceRadarWebNG.Edge.ReleaseSourceImporter do
  @moduledoc """
  Imports signed agent release metadata from repository-hosted release assets.
  """

  alias ServiceRadar.HTTP.EgressClient
  alias ServiceRadarWebNG.Edge.ReleaseFetchPolicy
  alias ServiceRadarWebNG.ReleaseSourceCache

  @default_manifest_asset_name "serviceradar-agent-release-manifest.json"
  @default_signature_asset_name "serviceradar-agent-release-manifest.sig"
  @default_recent_release_limit 5
  @max_recent_release_scan_limit 50
  @recent_releases_cache_ttl_ms 120_000
  @max_asset_redirects 5
  @default_provider "github"
  @github_host "github.com"
  @github_api_host "api.github.com"
  @default_repo_url "https://github.com/carverauto/serviceradar"
  @github_asset_hosts [
    @github_host,
    @github_api_host,
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "github-releases.githubusercontent.com"
  ]
  @type import_attrs :: %{optional(:provider) => String.t(), optional(String.t()) => String.t()}

  @spec default_manifest_asset_name() :: String.t()
  def default_manifest_asset_name, do: @default_manifest_asset_name

  @spec default_signature_asset_name() :: String.t()
  def default_signature_asset_name, do: @default_signature_asset_name

  @spec default_repo_url() :: String.t()
  def default_repo_url, do: @default_repo_url

  @spec list_recent_releases(import_attrs(), pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, String.t()}
  def list_recent_releases(attrs, limit \\ @default_recent_release_limit, opts \\ [])

  def list_recent_releases(attrs, limit, opts) when is_map(attrs) and is_list(opts) do
    manifest_asset_name =
      normalize_string(Map.get(attrs, "manifest_asset_name") || Map.get(attrs, :manifest_asset_name)) ||
        @default_manifest_asset_name

    signature_asset_name =
      normalize_string(Map.get(attrs, "signature_asset_name") || Map.get(attrs, :signature_asset_name)) ||
        @default_signature_asset_name

    with {:ok, repo} <- import_repo(attrs) do
      normalized_limit = normalize_limit(limit)
      force? = Keyword.get(opts, :force, false) == true
      ttl_ms = Keyword.get(opts, :cache_ttl_ms, @recent_releases_cache_ttl_ms)
      now_ms = System.monotonic_time(:millisecond)

      cache_key =
        {repo.provider, repo.repo_url, manifest_asset_name, signature_asset_name, normalized_limit, http_client()}

      case recent_releases_cache_lookup(cache_key, force?, ttl_ms, now_ms) do
        {:ok, cached_releases} ->
          {:ok, cached_releases}

        :miss ->
          with {:ok, releases} <- fetch_recent_releases(repo, recent_release_scan_limit(limit)) do
            summarized =
              releases
              |> Enum.map(&summarize_release(&1, manifest_asset_name, signature_asset_name))
              |> Enum.reject(&is_nil(&1))
              |> Enum.filter(&agent_release_candidate?/1)
              |> Enum.sort_by(&release_sort_key/1)
              |> Enum.take(normalized_limit)

            if is_integer(ttl_ms) and ttl_ms > 0 do
              ReleaseSourceCache.put(cache_key, summarized, now_ms + ttl_ms)
            end

            {:ok, summarized}
          end
      end
    end
  end

  def list_recent_releases(_attrs, _limit, _opts), do: {:error, "Release import settings are invalid"}

  @spec import(import_attrs()) :: {:ok, map()} | {:error, String.t()}
  def import(attrs) when is_map(attrs) do
    release_tag = Map.get(attrs, "release_tag") || Map.get(attrs, :release_tag)

    manifest_asset_name =
      normalize_string(Map.get(attrs, "manifest_asset_name") || Map.get(attrs, :manifest_asset_name)) ||
        @default_manifest_asset_name

    signature_asset_name =
      normalize_string(Map.get(attrs, "signature_asset_name") || Map.get(attrs, :signature_asset_name)) ||
        @default_signature_asset_name

    with {:ok, provider} <- selected_provider(attrs),
         {:ok, repo} <- import_repo(attrs),
         {:ok, tag} <- require_value(release_tag, "Release tag is required"),
         {:ok, release} <- fetch_release(repo, tag),
         {:ok, manifest_asset} <- fetch_release_asset(release, manifest_asset_name),
         {:ok, signature_asset} <- fetch_release_asset(release, signature_asset_name),
         {:ok, manifest_json} <- fetch_binary_asset(repo, manifest_asset),
         {:ok, signature} <- fetch_signature(repo, signature_asset),
         {:ok, manifest} <- decode_manifest(manifest_json),
         {:ok, version} <- manifest_version(manifest) do
      source_metadata =
        maybe_put_asset_api_urls(
          %{
            "type" => "repo_release",
            "provider" => provider,
            "repo_url" => repo.repo_url,
            "release_tag" => tag,
            "release_name" => normalize_string(Map.get(release, "name")),
            "release_url" => normalize_string(Map.get(release, "html_url")),
            "manifest_asset_name" => manifest_asset_name,
            "signature_asset_name" => signature_asset_name,
            "imported_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
          },
          extract_asset_api_urls(repo, release)
        )

      {:ok,
       %{
         version: version,
         signature: signature,
         release_notes: normalize_string(Map.get(release, "body")),
         manifest: manifest,
         metadata: %{
           "source" => source_metadata
         }
       }}
    end
  end

  def import(_attrs), do: {:error, "Release import settings are invalid"}

  defp selected_provider(attrs) when is_map(attrs) do
    raw = Map.get(attrs, "provider") || Map.get(attrs, :provider) || @default_provider

    case normalize_provider(raw) do
      "github" -> {:ok, "github"}
      _other -> {:error, "GitHub is the only supported release provider"}
    end
  end

  defp import_repo(attrs) when is_map(attrs) do
    repo_url = Map.get(attrs, "repo_url") || Map.get(attrs, :repo_url)

    with {:ok, provider} <- selected_provider(attrs) do
      parse_repo_url(provider, repo_url)
    end
  end

  defp parse_repo_url("github", url) do
    with {:ok, %URI{scheme: "https", host: @github_host} = uri} <- parse_uri(url),
         {:ok, owner, repo} <- repo_owner_and_name(uri.path) do
      {:ok,
       %{
         provider: "github",
         repo_url: "https://#{host_port(uri)}/#{owner}/#{repo}",
         api_base_url: "https://#{@github_api_host}",
         owner: owner,
         repo: repo
       }}
    else
      _ ->
        {:error, "GitHub repository URL must look like https://github.com/<owner>/<repo>"}
    end
  end

  defp parse_uri(nil), do: {:error, :missing_repo_url}
  defp parse_uri(""), do: {:error, :missing_repo_url}

  defp parse_uri(url) when is_binary(url) do
    uri = url |> String.trim() |> URI.parse()

    if is_binary(uri.host) and uri.host != "" do
      {:ok, uri}
    else
      {:error, :invalid_repo_url}
    end
  end

  defp parse_uri(_url), do: {:error, :invalid_repo_url}

  defp host_port(%URI{scheme: "https", host: host, port: 443}), do: host
  defp host_port(%URI{scheme: "http", host: host, port: 80}), do: host
  defp host_port(%URI{host: host, port: nil}), do: host
  defp host_port(%URI{host: host, port: port}), do: "#{host}:#{port}"

  defp repo_owner_and_name(path) when is_binary(path) do
    case path |> String.split("/", trim: true) |> Enum.take(2) do
      [owner, repo] ->
        repo = String.trim_trailing(repo, ".git")

        if owner != "" and repo != "" do
          {:ok, owner, repo}
        else
          {:error, :invalid_repo_path}
        end

      _ ->
        {:error, :invalid_repo_path}
    end
  end

  defp fetch_release(repo, tag) do
    url = "#{repo.api_base_url}/repos/#{repo.owner}/#{repo.repo}/releases/tags/#{URI.encode(tag)}"

    with {:ok, request_url} <- validate_provider_api_url(repo, url),
         {:ok, response} <-
           request(request_url, headers: api_headers(repo.provider), decode_body: true) do
      case response do
        %Req.Response{status: 200, body: body} when is_map(body) ->
          {:ok, body}

        %Req.Response{status: 404} ->
          {:error, "Release tag #{tag} was not found for #{repo.owner}/#{repo.repo}"}

        %Req.Response{status: status} ->
          {:error, "Release import failed with HTTP #{status}"}
      end
    else
      {:error, reason} ->
        {:error, "Release import failed: #{format_request_error(reason)}"}
    end
  end

  # `scan_limit` is wider than the visible limit: add-on releases and drafts
  # share the release list, and the newest agent releases can sit behind them.
  defp fetch_recent_releases(repo, scan_limit) do
    url =
      "#{repo.api_base_url}/repos/#{repo.owner}/#{repo.repo}/releases?per_page=#{scan_limit}"

    with {:ok, request_url} <- validate_provider_api_url(repo, url),
         {:ok, response} <-
           request(request_url, headers: api_headers(repo.provider), decode_body: true) do
      case response do
        %Req.Response{status: 200, body: body} when is_list(body) ->
          {:ok, body}

        %Req.Response{status: 200, body: _body} ->
          {:error, "Release browser returned an unexpected payload"}

        %Req.Response{status: status} ->
          {:error, "Recent releases could not be loaded (HTTP #{status})"}
      end
    else
      {:error, reason} ->
        {:error, "Recent releases could not be loaded: #{format_request_error(reason)}"}
    end
  end

  defp recent_releases_cache_lookup(_key, true, _ttl_ms, _now_ms), do: :miss

  defp recent_releases_cache_lookup(key, false, ttl_ms, now_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    ReleaseSourceCache.get(key, now_ms)
  end

  defp recent_releases_cache_lookup(_key, false, _ttl_ms, _now_ms), do: :miss

  defp normalize_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, 5)
  defp normalize_limit(_limit), do: @default_recent_release_limit

  defp recent_release_scan_limit(limit) do
    limit
    |> normalize_limit()
    |> Kernel.*(10)
    |> min(@max_recent_release_scan_limit)
  end

  defp fetch_release_asset(release, asset_name) do
    assets = List.wrap(Map.get(release, "assets"))

    case Enum.find(assets, &(normalize_string(Map.get(&1, "name")) == asset_name)) do
      nil -> {:error, "Release asset #{asset_name} was not found"}
      asset -> {:ok, asset}
    end
  end

  defp fetch_binary_asset(repo, asset) do
    browser_url = normalize_string(Map.get(asset, "browser_download_url"))
    api_url = normalize_string(Map.get(asset, "url"))

    {primary_url, primary_mode, fallback_url, fallback_mode} =
      if is_binary(browser_url) do
        {browser_url, :asset, api_url, :api}
      else
        {api_url, :api, nil, :asset}
      end

    with {:ok, asset_url} <- require_value(primary_url, "Release asset URL is missing"),
         {:ok, request_url} <- validate_provider_asset_url(repo, asset_url) do
      case fetch_binary_asset_raw(repo, request_url, @max_asset_redirects, primary_mode) do
        {:ok, body} ->
          {:ok, body}

        {:error, reason} ->
          maybe_fallback_binary_asset(repo, fallback_url, request_url, fallback_mode, reason)
      end
    end
  end

  defp maybe_fallback_binary_asset(repo, fallback_url, primary_url, fallback_mode, reason) do
    with true <- timeout_error?(reason),
         true <- is_binary(fallback_url) and fallback_url != primary_url,
         {:ok, validated_fallback_url} <- validate_provider_asset_url(repo, fallback_url),
         {:ok, body} <-
           fetch_binary_asset_raw(repo, validated_fallback_url, @max_asset_redirects, fallback_mode) do
      {:ok, body}
    else
      {:error, fallback_reason} ->
        {:error, format_asset_download_error(fallback_reason)}

      _ ->
        {:error, format_asset_download_error(reason)}
    end
  end

  defp format_asset_download_error(:redirect_limit_exceeded) do
    "Release asset download exceeded redirect limit"
  end

  defp format_asset_download_error({:http_status, status}) do
    "Release asset download failed with HTTP #{status}"
  end

  defp format_asset_download_error(reason) do
    "Release asset download failed: #{format_request_error(reason)}"
  end

  defp fetch_binary_asset_raw(_repo, _asset_url, remaining_redirects, _mode) when remaining_redirects < 0 do
    {:error, :redirect_limit_exceeded}
  end

  defp fetch_binary_asset_raw(repo, asset_url, remaining_redirects, mode) do
    headers =
      case mode do
        :api -> asset_api_headers(repo.provider, asset_url)
        :asset -> asset_headers(repo.provider, asset_url)
      end

    case request(asset_url, headers: headers, decode_body: false) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: 200, body: body}} ->
        {:ok, IO.iodata_to_binary(body)}

      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
        with {:ok, redirect_url} <- redirect_location(asset_url, response),
             {:ok, request_url} <- validate_provider_asset_url(repo, redirect_url) do
          fetch_binary_asset_raw(repo, request_url, remaining_redirects - 1, :asset)
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp extract_asset_api_urls(repo, release) when is_map(release) do
    release
    |> Map.get("assets")
    |> List.wrap()
    |> Enum.reduce(%{}, fn
      asset, acc when is_map(asset) ->
        with {:ok, browser_url} <-
               validate_provider_asset_url(repo, Map.get(asset, "browser_download_url")),
             {:ok, api_url} <- validate_provider_asset_url(repo, Map.get(asset, "url")),
             true <- browser_url != api_url do
          Map.put(acc, browser_url, api_url)
        else
          _ -> acc
        end

      _other, acc ->
        acc
    end)
  end

  defp maybe_put_asset_api_urls(source_metadata, asset_api_urls)
       when is_map(asset_api_urls) and map_size(asset_api_urls) > 0 do
    Map.put(source_metadata, "asset_api_urls", asset_api_urls)
  end

  defp maybe_put_asset_api_urls(source_metadata, _asset_api_urls), do: source_metadata

  defp timeout_error?(:timeout), do: true
  defp timeout_error?(:connect_timeout), do: true
  defp timeout_error?(%Req.TransportError{reason: reason}), do: timeout_error?(reason)
  defp timeout_error?(_reason), do: false

  defp fetch_signature(repo, asset) do
    with {:ok, signature_blob} <- fetch_binary_asset(repo, asset) do
      require_value(signature_blob, "Release signature asset is empty")
    end
  end

  defp summarize_release(release, manifest_asset_name, signature_asset_name) when is_map(release) do
    tag = normalize_string(Map.get(release, "tag_name"))
    assets = List.wrap(Map.get(release, "assets"))

    if is_nil(tag) do
      nil
    else
      manifest_present? = release_asset_present?(assets, manifest_asset_name)
      signature_present? = release_asset_present?(assets, signature_asset_name)

      %{
        tag: tag,
        name: normalize_string(Map.get(release, "name")) || tag,
        body: normalize_string(Map.get(release, "body")),
        html_url: normalize_string(Map.get(release, "html_url")),
        published_at:
          normalize_string(Map.get(release, "published_at")) ||
            normalize_string(Map.get(release, "created_at")),
        draft?: Map.get(release, "draft") == true,
        prerelease?: Map.get(release, "prerelease") == true,
        manifest_present?: manifest_present?,
        signature_present?: signature_present?,
        import_ready?: manifest_present? and signature_present?,
        asset_names:
          assets
          |> Enum.map(&normalize_string(Map.get(&1, "name")))
          |> Enum.reject(&is_nil/1)
      }
    end
  end

  defp summarize_release(_release, _manifest_asset_name, _signature_asset_name), do: nil

  defp agent_release_candidate?(%{manifest_present?: manifest_present?, signature_present?: signature_present?}) do
    manifest_present? or signature_present?
  end

  defp agent_release_candidate?(_release), do: false

  # GitHub returns drafts at the top of /releases regardless of date; place
  # published releases ahead of drafts, newest first within each group.
  defp release_sort_key(release) do
    {if(release.draft?, do: 1, else: 0), -published_at_unix(release.published_at)}
  end

  defp published_at_unix(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime, :microsecond)
      {:error, _reason} -> 0
    end
  end

  defp published_at_unix(_timestamp), do: 0

  defp release_asset_present?(assets, asset_name) when is_list(assets) do
    Enum.any?(assets, &(normalize_string(Map.get(&1, "name")) == asset_name))
  end

  defp decode_manifest(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = manifest} -> {:ok, manifest}
      {:ok, _other} -> {:error, "Release manifest asset must contain a JSON object"}
      {:error, _reason} -> {:error, "Release manifest asset is not valid JSON"}
    end
  end

  defp manifest_version(manifest) when is_map(manifest) do
    manifest
    |> Map.get("version")
    |> require_value("Release manifest must include a version")
  end

  defp require_value(value, message) do
    case normalize_string(value) do
      nil -> {:error, message}
      present -> {:ok, present}
    end
  end

  defp normalize_provider(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_provider(value) when is_atom(value) and value not in [nil, false, true] do
    value |> Atom.to_string() |> normalize_provider()
  end

  defp normalize_provider(_value), do: nil

  defp normalize_string(nil), do: nil

  defp normalize_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp normalize_string(value), do: value |> to_string() |> normalize_string()

  defp api_headers("github") do
    [{"user-agent", "serviceradar"}, {"accept", "application/vnd.github+json"} | auth_headers("github")]
  end

  defp asset_headers(provider, url) do
    headers = [{"user-agent", "serviceradar"}]

    if auth_host?(provider, url) do
      headers ++ auth_headers(provider)
    else
      headers
    end
  end

  defp asset_api_headers(provider, url) do
    headers = [{"user-agent", "serviceradar"}, {"accept", "application/octet-stream"}]

    if auth_host?(provider, url) do
      headers ++ auth_headers(provider)
    else
      headers
    end
  end

  defp auth_headers("github") do
    case Application.get_env(:serviceradar_web_ng, :agent_release_import_github_token) ||
           System.get_env("GITHUB_TOKEN") ||
           System.get_env("GH_TOKEN") do
      nil -> []
      token -> [{"authorization", "Bearer #{token}"}]
    end
  end

  defp http_client do
    Application.get_env(:serviceradar_web_ng, :agent_release_import_http_client, EgressClient)
  end

  defp request(url, opts) do
    decode_body? = Keyword.get(opts, :decode_body, false)

    request_opts =
      opts
      |> Keyword.put(:redirect, false)
      |> Keyword.merge(ReleaseFetchPolicy.req_opts())

    client = http_client()

    cond do
      decode_body? and function_exported?(client, :fetch_json, 2) ->
        client.fetch_json(url, Keyword.delete(request_opts, :decode_body))

      not decode_body? and function_exported?(client, :fetch_body, 2) ->
        client.fetch_body(url, Keyword.delete(request_opts, :decode_body))

      function_exported?(client, :get, 2) ->
        client.get(url, request_opts)

      true ->
        EgressClient.fetch_body(url, Keyword.delete(request_opts, :decode_body))
    end
  end

  defp validate_provider_api_url(repo, url) do
    with {:ok, uri} <- validate_url(url),
         true <- trusted_api_host?(repo.provider, uri.host) do
      {:ok, URI.to_string(uri)}
    else
      false -> {:error, "release provider URL is not trusted"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_provider_asset_url(repo, url) do
    with {:ok, uri} <- validate_url(url),
         true <- trusted_asset_host?(repo.provider, uri.host) do
      {:ok, URI.to_string(uri)}
    else
      false -> {:error, "release asset URL is not trusted"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_url(url) do
    case URI.parse(String.trim(to_string(url))) do
      %URI{scheme: "https", host: host} = uri when host in @github_asset_hosts ->
        {:ok, uri}

      _ ->
        case ReleaseFetchPolicy.validate(url) do
          {:ok, %URI{scheme: "https"} = uri} -> {:ok, uri}
          {:error, _reason} = error -> error
          _ -> {:error, :disallowed_url}
        end
    end
  end

  defp trusted_api_host?("github", host), do: host == @github_api_host
  defp trusted_api_host?(_, _host), do: false

  defp trusted_asset_host?("github", host), do: host in @github_asset_hosts
  defp trusted_asset_host?(_, _host), do: false

  defp auth_host?(provider, url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) ->
        case provider do
          "github" -> host in [@github_host, @github_api_host]
          _ -> false
        end

      _ ->
        false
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

  defp format_request_error(:disallowed_host), do: "destination host is not allowed"
  defp format_request_error(:disallowed_scheme), do: "destination scheme is not allowed"
  defp format_request_error(:dns_resolution_failed), do: "destination host could not be resolved"
  defp format_request_error(:invalid_url), do: "destination URL is invalid"
  defp format_request_error(:missing_redirect_location), do: "redirect location is missing"
  defp format_request_error(:redirect_limit_exceeded), do: "Release asset download exceeded redirect limit"
  defp format_request_error({:http_status, status}), do: "HTTP #{status}"
  defp format_request_error(reason) when is_binary(reason), do: reason
  defp format_request_error(reason), do: inspect(reason)
end
