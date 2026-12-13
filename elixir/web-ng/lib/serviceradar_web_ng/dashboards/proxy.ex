defmodule ServiceRadarWebNG.Dashboards.Proxy do
  @moduledoc """
  Generic, manifest-declared control-plane HTTP proxy for browser dashboard packages.

  Any approved dashboard package that declares the `"api.proxy"` capability and an
  `api_proxy` block in its `manifest.json` can call its upstream HTTPS API through
  `/api/dashboards/:slug/proxy/*path` without adding product-specific Elixir code
  to ServiceRadar.

  Security invariants:
  - Routes are matched strictly against the enabled package's validated manifest
    `api_proxy.routes` list (method, literal segments, and typed `:param` segments).
  - Path traversal, percent-encoded slashes/dots, control characters, and `token`
    query parameters are rejected fail-closed.
  - Upstream base URLs must pass HTTPS + SSRF validation (`HorizonProxy.Upstream.validate_base_url/1`)
    and match `api_proxy.allowed_hosts` (unless resolved via an approved built-in integration).
  - Credentials are resolved server-side from `ServiceRadar.Credentials.SecretBroker`
    (or the declared integration) and injected into upstream headers — never exposed
    to the browser and never logged.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.SecretBroker
  alias ServiceRadarWebNG.HorizonProxy.Upstream, as: HorizonUpstream

  require Logger

  @receive_timeout_ms 15_000
  @connect_timeout_ms 5_000
  @get_max_retries 2
  @get_retry_delay_ms 50

  @default_accept_header "application/json"
  @max_accept_header_bytes 512
  @default_response_content_type "application/json; charset=utf-8"
  @control_chars_regex ~r/[\x00-\x1F\x7F]/
  @accept_header_regex ~r/\A[A-Za-z0-9!#$%&'*+.^_`|~\/,;=\- "]+\z/

  @allowed_non_json_media_types MapSet.new([
                                  "application/vnd.apache.arrow.stream",
                                  "application/vnd.apache.arrow.file",
                                  "application/octet-stream",
                                  "application/gzip",
                                  "text/csv"
                                ])
  @allowed_json_media_types MapSet.new([
                              "application/json",
                              "application/problem+json",
                              "application/x-ndjson",
                              "application/ndjson",
                              "application/vnd.api+json",
                              "application/ld+json"
                            ])

  @param_patterns %{
    "id" => ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/,
    "asn" => ~r/\A(?:[Aa][Ss])?[1-9][0-9]{0,9}\z/,
    "slug" => ~r/\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/,
    "uuid" => ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/,
    "int" => ~r/\A[0-9]{1,18}\z/
  }

  @type route_match :: %{
          upstream_path: String.t(),
          required_permission: String.t(),
          method: :get | :post | :patch | :delete
        }

  @type upstream_config :: %{
          base_url: String.t(),
          auth_headers: [{String.t(), String.t()}]
        }

  @doc """
  Matches an incoming request against a validated manifest `api_proxy` map.
  """
  @spec resolve_route(map(), String.t(), [String.t()], String.t()) ::
          {:ok, route_match()} | {:error, :not_found}
  def resolve_route(%{"routes" => routes}, method, path_segments, raw_request_path)
      when is_list(routes) and is_binary(method) and is_list(path_segments) and is_binary(raw_request_path) do
    with :ok <- validate_raw_request_path(raw_request_path),
         {:ok, method_atom, method_up} <- normalize_method(method),
         {:ok, normalized_segments} <- normalize_segments(path_segments),
         {:ok, permission} <- match_declared_route(routes, method_up, normalized_segments) do
      {:ok,
       %{
         upstream_path: "/" <> Enum.join(normalized_segments, "/"),
         required_permission: permission,
         method: method_atom
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  def resolve_route(_api_proxy, _method, _path_segments, _raw_request_path), do: {:error, :not_found}

  @doc """
  Validates a query string for forwarding. Rejects control characters, malformed
  percent-encoding, and `token` query parameters.
  """
  @spec validate_query_string(String.t() | nil) :: {:ok, String.t()} | {:error, :invalid_query}
  def validate_query_string(nil), do: {:ok, ""}
  def validate_query_string(""), do: {:ok, ""}

  def validate_query_string(query_string) when is_binary(query_string) do
    cond do
      not valid_query_syntax?(query_string) -> {:error, :invalid_query}
      has_token_query_param?(query_string) -> {:error, :invalid_query}
      true -> {:ok, query_string}
    end
  end

  def validate_query_string(_), do: {:error, :invalid_query}

  @doc """
  Resolves the upstream base URL and server-side authentication headers for a
  dashboard instance from its manifest `api_proxy` declaration and instance settings.
  """
  @spec resolve_upstream(map(), map(), keyword()) ::
          {:ok, upstream_config()} | {:error, :not_configured | :invalid_upstream_url | :host_not_allowed}
  def resolve_upstream(api_proxy, instance_settings, opts \\ [])

  def resolve_upstream(api_proxy, instance_settings, opts) when is_map(api_proxy) and is_map(instance_settings) do
    case Application.get_env(:serviceradar_web_ng, :dashboard_proxy_upstream_resolver) do
      resolver when is_function(resolver, 2) ->
        validate_resolved_upstream(resolver.(api_proxy, instance_settings), api_proxy)

      _ ->
        do_resolve_upstream(api_proxy, instance_settings, opts)
    end
  end

  def resolve_upstream(_api_proxy, _instance_settings, _opts), do: {:error, :not_configured}

  @doc """
  Forwards a matched request to the resolved upstream with server-side auth headers.
  """
  @spec forward(route_match(), upstream_config(), keyword()) ::
          {:ok, %{status: pos_integer(), content_type: String.t(), body: binary()}}
          | {:error, :upstream_timeout | :upstream_unavailable}
  def forward(route, upstream, opts \\ []) do
    query_string = Keyword.get(opts, :query_string, "")
    body = Keyword.get(opts, :body)
    accept = opts |> Keyword.get(:accept) |> sanitize_accept_header()
    url = build_upstream_url(upstream.base_url, route.upstream_path, query_string)

    headers =
      upstream.auth_headers
      |> Kernel.++([{"accept", accept}])
      |> maybe_put_content_type(route.method, body)

    base_opts =
      [
        method: route.method,
        url: url,
        headers: headers,
        receive_timeout: @receive_timeout_ms,
        redirect: false,
        decode_body: false
      ] ++ finch_opts() ++ retry_opts(route.method)

    req_opts = maybe_put_body(base_opts, route.method, body)

    http_client =
      Application.get_env(:serviceradar_web_ng, :dashboard_proxy_http_client, &Req.request/1)

    case http_client.(req_opts) do
      {:ok, %Req.Response{status: status, headers: resp_headers, body: resp_body}} ->
        {:ok,
         %{
           status: status,
           content_type: extract_response_content_type(resp_headers),
           body: normalize_response_body(resp_body)
         }}

      {:error, %{reason: :timeout}} ->
        Logger.warning("Dashboard proxy upstream request timed out for #{route.upstream_path}")
        {:error, :upstream_timeout}

      {:error, reason} ->
        Logger.warning("Dashboard proxy upstream request failed for #{route.upstream_path}: #{sanitize_error(reason)}")
        {:error, :upstream_unavailable}
    end
  end

  # --- Upstream Resolution ---

  defp do_resolve_upstream(api_proxy, instance_settings, opts) do
    auth = Map.get(api_proxy, "auth") || %{"type" => "bearer"}

    case Map.get(auth, "integration") do
      "horizon" ->
        resolve_horizon_integration(api_proxy)

      nil ->
        resolve_settings_upstream(api_proxy, auth, instance_settings, opts)

      _other ->
        {:error, :not_configured}
    end
  end

  defp resolve_horizon_integration(api_proxy) do
    with {:ok, %{base_url: base_url, api_key: api_key}} <- HorizonUpstream.resolve(),
         {:ok, normalized_base} <- validate_base_url_and_host(base_url, api_proxy, false) do
      {:ok,
       %{
         base_url: normalized_base,
         auth_headers: [{"authorization", "Bearer #{api_key}"}]
       }}
    end
  end

  defp resolve_settings_upstream(api_proxy, auth, instance_settings, opts) do
    base_url_key = Map.get(auth, "base_url_setting") || "api_base_url"
    raw_base_url = fetch_setting(instance_settings, base_url_key)

    with {:ok, base_url} <- require_present_string(raw_base_url),
         {:ok, normalized_base} <- validate_base_url_and_host(base_url, api_proxy, true),
         {:ok, auth_headers} <- resolve_auth_headers(auth, instance_settings, opts) do
      {:ok, %{base_url: normalized_base, auth_headers: auth_headers}}
    end
  end

  defp require_present_string(value) do
    case present_string(value) do
      str when is_binary(str) -> {:ok, str}
      nil -> {:error, :not_configured}
    end
  end

  defp validate_resolved_upstream({:ok, %{base_url: base_url, auth_headers: headers}}, api_proxy)
       when is_binary(base_url) and is_list(headers) do
    require_allowed_host? = is_nil(get_in(api_proxy, ["auth", "integration"]))

    with {:ok, normalized_base} <- validate_base_url_and_host(base_url, api_proxy, require_allowed_host?) do
      {:ok, %{base_url: normalized_base, auth_headers: headers}}
    end
  end

  defp validate_resolved_upstream({:error, _reason} = err, _api_proxy), do: err
  defp validate_resolved_upstream(_other, _api_proxy), do: {:error, :not_configured}

  defp validate_base_url_and_host(base_url, api_proxy, require_allowed_host?) do
    with {:ok, normalized_base} <- HorizonUpstream.validate_base_url(base_url),
         :ok <- check_allowed_host(normalized_base, Map.get(api_proxy, "allowed_hosts") || [], require_allowed_host?) do
      {:ok, normalized_base}
    end
  end

  defp check_allowed_host(_base_url, [], false), do: :ok
  defp check_allowed_host(_base_url, [], true), do: {:error, :host_not_allowed}

  defp check_allowed_host(base_url, allowed_hosts, _require?) do
    case URI.parse(base_url) do
      %URI{host: host} when is_binary(host) ->
        if String.downcase(host) in allowed_hosts do
          :ok
        else
          {:error, :host_not_allowed}
        end

      _ ->
        {:error, :invalid_upstream_url}
    end
  end

  defp resolve_auth_headers(%{"type" => "none"}, _settings, _opts), do: {:ok, []}

  defp resolve_auth_headers(%{"type" => type} = auth, settings, opts) when type in ["bearer", "header"] do
    cred_key = Map.get(auth, "credential_setting") || "api_key_secret_id"
    secret_id = present_string(fetch_setting(settings, cred_key))
    header = Map.get(auth, "header") || if(type == "bearer", do: "authorization")
    prefix = Map.get(auth, "prefix") || if(type == "bearer", do: "Bearer ", else: "")

    with id when is_binary(id) <- secret_id || {:error, :not_configured},
         hdr when is_binary(hdr) <- header || {:error, :not_configured},
         {:ok, secret_value} <- resolve_secret(id, opts) do
      {:ok, [{hdr, prefix <> secret_value}]}
    end
  end

  defp resolve_auth_headers(_auth, _settings, _opts), do: {:error, :not_configured}

  defp resolve_secret(secret_id, opts) do
    actor = Keyword.get(opts, :actor) || SystemActor.system(:dashboard_proxy)

    resolver =
      Application.get_env(
        :serviceradar_web_ng,
        :dashboard_proxy_secret_resolver,
        &default_secret_resolver/2
      )

    case resolver.(secret_id, actor) do
      {:ok, value} when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, :not_configured}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :not_configured}
    end
  end

  defp default_secret_resolver(secret_id, actor) do
    case SecretBroker.resolve_network_credential_secret(secret_id,
           actor: actor,
           purpose: :dashboard_proxy
         ) do
      {:ok, payload} when is_map(payload) ->
        extract_secret_string(payload)

      _ ->
        {:error, :not_configured}
    end
  end

  defp extract_secret_string(map) when is_map(map) do
    candidate =
      Enum.find_value(
        ["api_key", :api_key, "token", :token, "secret", :secret, "value", :value, "password", :password],
        fn key -> present_string(Map.get(map, key)) end
      )

    if is_binary(candidate), do: {:ok, candidate}, else: {:error, :not_configured}
  end

  defp fetch_setting(settings, key) when is_map(settings) and is_binary(key) do
    Map.get(settings, key) ||
      Enum.find_value(settings, fn
        {k, v} when is_atom(k) -> if Atom.to_string(k) == key, do: v
        _ -> nil
      end)
  end

  defp present_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_string(_), do: nil

  # --- Route Matching ---

  defp match_declared_route(routes, method_up, segments) do
    case Enum.find(routes, &route_matches?(&1, method_up, segments)) do
      %{"permission" => permission} when is_binary(permission) -> {:ok, permission}
      _ -> {:error, :not_found}
    end
  end

  defp route_matches?(%{"method" => method, "path" => path} = route, method_up, segments)
       when is_binary(method) and is_binary(path) do
    if String.upcase(method) == method_up do
      pattern_segments = path |> String.trim_leading("/") |> String.split("/")
      param_types = Map.get(route, "params") || %{}

      length(pattern_segments) == length(segments) and
        pattern_segments
        |> Enum.zip(segments)
        |> Enum.all?(fn {pat, actual} -> segment_matches?(pat, actual, param_types) end)
    else
      false
    end
  end

  defp route_matches?(_route, _method_up, _segments), do: false

  defp segment_matches?(":" <> param_name, actual, param_types) do
    type = Map.get(param_types, param_name, "id")
    pattern = Map.get(@param_patterns, type, @param_patterns["id"])

    actual not in [".", ".."] and not String.contains?(actual, "..") and
      Regex.match?(pattern, actual)
  end

  defp segment_matches?(literal, actual, _param_types), do: literal == actual

  defp validate_raw_request_path(raw_path) do
    lower = String.downcase(raw_path)

    if String.contains?(lower, ["..", "%2f", "%5c", "%2e", "\\", "\0", "\r", "\n"]) do
      {:error, :invalid_path}
    else
      :ok
    end
  end

  defp normalize_method(method) do
    case String.upcase(method) do
      "GET" -> {:ok, :get, "GET"}
      "POST" -> {:ok, :post, "POST"}
      "PATCH" -> {:ok, :patch, "PATCH"}
      "DELETE" -> {:ok, :delete, "DELETE"}
      _ -> {:error, :unsupported_method}
    end
  end

  defp normalize_segments([]), do: {:error, :invalid_segment}

  defp normalize_segments(segments) do
    if Enum.all?(segments, &safe_segment?/1) do
      {:ok, segments}
    else
      {:error, :invalid_segment}
    end
  end

  defp safe_segment?(seg) when is_binary(seg) do
    seg != "" and seg not in [".", ".."] and
      not String.contains?(seg, ["/", "\\", "..", "%", "\0", "\r", "\n"])
  end

  defp safe_segment?(_), do: false

  defp valid_query_syntax?(query_string) do
    not Regex.match?(~r/%(?![0-9A-Fa-f]{2})/, query_string) and
      match?({:ok, %URI{query: ^query_string, fragment: nil}}, URI.new("?" <> query_string))
  end

  defp has_token_query_param?(query_string) do
    query_string
    |> URI.query_decoder(:rfc3986)
    |> Enum.any?(fn {key, _val} -> String.downcase(key) == "token" end)
  rescue
    ArgumentError -> true
  end

  # --- HTTP Helpers ---

  defp build_upstream_url(base_url, upstream_path, ""), do: base_url <> upstream_path
  defp build_upstream_url(base_url, upstream_path, qs), do: base_url <> upstream_path <> "?" <> qs

  defp finch_opts do
    if Process.whereis(ServiceRadarWebNG.HorizonFinch) do
      [finch: [name: ServiceRadarWebNG.HorizonFinch]]
    else
      [
        finch: [
          conn_opts: [transport_opts: [timeout: @connect_timeout_ms]],
          conn_max_idle_time: 10_000
        ]
      ]
    end
  end

  defp retry_opts(:get) do
    [
      retry: &retry_transient_get?/2,
      max_retries: @get_max_retries,
      retry_delay: fn _attempt -> @get_retry_delay_ms end
    ]
  end

  defp retry_opts(_method), do: [retry: false]

  defp retry_transient_get?(_req, %Req.TransportError{reason: reason})
       when reason in [:closed, :econnreset, :econnaborted, :epipe], do: true

  defp retry_transient_get?(_req, _resp_or_error), do: false

  defp maybe_put_content_type(headers, method, body) when method in [:post, :patch] and is_binary(body) do
    [{"content-type", "application/json"} | headers]
  end

  defp maybe_put_content_type(headers, _method, _body), do: headers

  defp maybe_put_body(opts, method, body) when method in [:post, :patch] and is_binary(body) do
    Keyword.put(opts, :body, body)
  end

  defp maybe_put_body(opts, _method, _body), do: opts

  defp sanitize_accept_header(accept) when is_binary(accept) do
    trimmed = String.trim(accept)

    if trimmed != "" and byte_size(trimmed) <= @max_accept_header_bytes and
         not Regex.match?(@control_chars_regex, trimmed) and
         Regex.match?(@accept_header_regex, trimmed) do
      trimmed
    else
      @default_accept_header
    end
  end

  defp sanitize_accept_header(_), do: @default_accept_header

  defp extract_response_content_type(headers) when is_map(headers) do
    headers
    |> Enum.find_value(fn {k, v} ->
      if String.downcase(to_string(k)) == "content-type" do
        case v do
          [first | _] -> first
          bin when is_binary(bin) -> bin
          _ -> nil
        end
      end
    end)
    |> sanitize_response_content_type()
  end

  defp extract_response_content_type(headers) when is_list(headers) do
    headers
    |> Enum.find_value(fn
      {k, v} -> if String.downcase(to_string(k)) == "content-type", do: v
      _ -> nil
    end)
    |> sanitize_response_content_type()
  end

  defp extract_response_content_type(_), do: @default_response_content_type

  defp sanitize_response_content_type(ct) when is_binary(ct) do
    trimmed = String.trim(ct)
    media_type = trimmed |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    cond do
      Regex.match?(@control_chars_regex, trimmed) -> @default_response_content_type
      MapSet.member?(@allowed_json_media_types, media_type) -> "#{media_type}; charset=utf-8"
      MapSet.member?(@allowed_non_json_media_types, media_type) -> media_type
      true -> @default_response_content_type
    end
  end

  defp sanitize_response_content_type(_), do: @default_response_content_type

  defp normalize_response_body(body) when is_binary(body), do: body
  defp normalize_response_body(body) when is_map(body) or is_list(body), do: Jason.encode!(body)
  defp normalize_response_body(_), do: ""

  defp sanitize_error(%Req.TransportError{reason: reason}), do: "Req.TransportError(#{inspect(reason)})"
  defp sanitize_error(%Req.HTTPError{reason: reason}), do: "Req.HTTPError(#{inspect(reason)})"
  defp sanitize_error(%{__struct__: mod}), do: inspect(mod)
  defp sanitize_error(reason) when is_atom(reason), do: inspect(reason)
  defp sanitize_error(_other), do: "upstream_error"
end
