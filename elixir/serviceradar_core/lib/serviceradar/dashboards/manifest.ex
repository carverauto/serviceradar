defmodule ServiceRadar.Dashboards.Manifest do
  @moduledoc """
  Validates and normalizes browser dashboard package manifests.

  Dashboard packages are browser-side renderer packages, not agent-executed
  plugins. The manifest is JSON so it can be validated consistently in the
  control plane and browser package host.
  """

  alias ServiceRadar.Dashboards.MobileView
  alias ServiceRadar.Plugins.ConfigSchema

  @enforce_keys [
    :id,
    :name,
    :version,
    :renderer,
    :data_frames,
    :capabilities,
    :settings_schema
  ]
  defstruct [
    :id,
    :name,
    :version,
    :description,
    :vendor,
    :renderer,
    :data_frames,
    :capabilities,
    :settings_schema,
    :source,
    :api_proxy,
    :mobile_view,
    :schema_version
  ]

  @type renderer :: %{
          required(:kind) => String.t(),
          required(:interface_version) => String.t(),
          required(:artifact) => String.t(),
          required(:sha256) => String.t(),
          optional(:entrypoint) => String.t(),
          optional(:exports) => [String.t()]
        }

  @type data_frame :: %{
          required(:id) => String.t(),
          required(:query) => String.t(),
          required(:encoding) => String.t(),
          optional(:required) => boolean(),
          optional(:limit) => pos_integer(),
          optional(:refresh_interval_ms) => pos_integer(),
          optional(:fields) => [String.t()],
          optional(:coordinates) => map()
        }

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          version: String.t(),
          description: String.t() | nil,
          vendor: String.t() | nil,
          renderer: renderer(),
          data_frames: [data_frame()],
          capabilities: [String.t()],
          settings_schema: map(),
          source: map(),
          api_proxy: map() | nil,
          mobile_view: map() | nil,
          schema_version: pos_integer()
        }

  @allowed_capabilities ~w(
    srql.execute
    saved_queries.read
    dashboard.preferences.read
    dashboard.preferences.write
    navigation.open
    popup.open
    details.open
    map.basemap.read
    map.deck.render
    camera.stream.view
    actions.invoke
    events.subscribe
    api.proxy
  )
  @allowed_encodings ~w(json_rows arrow_ipc)
  @allowed_proxy_methods ~w(GET POST PATCH DELETE)
  @allowed_proxy_auth_types ~w(bearer header none)
  @allowed_proxy_integrations ~w(horizon)
  @allowed_proxy_param_types ~w(id asn slug uuid int)
  @forbidden_proxy_headers MapSet.new([
                             "host",
                             "cookie",
                             "content-length",
                             "transfer-encoding",
                             "connection",
                             "upgrade"
                           ])
  @proxy_host_pattern ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\z/i
  @proxy_header_pattern ~r/\A[a-z][a-z0-9-]{0,63}\z/i
  @proxy_setting_key_pattern ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @proxy_permission_pattern ~r/\A[a-z][a-z0-9_.-]{1,127}\z/
  @proxy_literal_segment_pattern ~r/\A[A-Za-z0-9._-]{1,128}\z/
  @proxy_param_segment_pattern ~r/\A:([a-z][a-z0-9_]{0,31})\z/
  @max_proxy_hosts 16
  @max_proxy_routes 128
  @min_frame_refresh_interval_ms 1_000
  @max_frame_refresh_interval_ms 60_000
  @allowed_renderer_kinds ~w(browser_wasm browser_module built_in)
  @allowed_interface_versions ~w(dashboard-wasm-v1 dashboard-browser-module-v1 dashboard-built-in-v1)
  @id_pattern_source "^[a-z0-9][a-z0-9._-]{1,127}$"
  @id_pattern Regex.compile!(@id_pattern_source)
  @max_json_bytes 262_144

  @doc """
  Parse and validate a dashboard package manifest from JSON.
  """
  @spec from_json(binary()) :: {:ok, t()} | {:error, [String.t()]}
  def from_json(json) when is_binary(json) do
    with :ok <- validate_json_size(json),
         {:ok, value} <- Jason.decode(json),
         true <- is_map(value) do
      from_map(value)
    else
      false ->
        {:error, ["manifest json must decode to an object"]}

      {:error, %Jason.DecodeError{} = error} ->
        {:error, ["invalid json: #{Exception.message(error)}"]}

      {:error, errors} when is_list(errors) ->
        {:error, errors}
    end
  end

  def from_json(_json), do: {:error, ["manifest json must be a string"]}

  @doc """
  Validate a dashboard package manifest map.
  """
  @spec from_map(map()) :: {:ok, t()} | {:error, [String.t()]}
  def from_map(map) when is_map(map) do
    map = stringify_keys(map)
    errors = validate_root_keys(map, [])

    {schema_version, errors} =
      optional_positive_int(Map.get(map, "schema_version"), "schema_version", errors)

    {id, errors} = required_string(map, "id", errors)
    {name, errors} = required_string(map, "name", errors)
    {version, errors} = required_string(map, "version", errors)
    errors = validate_id(id, errors)
    errors = validate_semver(version, errors)

    {renderer, errors} = validate_renderer(Map.get(map, "renderer"), errors)
    {data_frames, errors} = validate_data_frames(Map.get(map, "data_frames"), errors)
    {capabilities, errors} = validate_capabilities(Map.get(map, "capabilities"), errors)
    {settings_schema, errors} = validate_settings_schema(Map.get(map, "settings_schema"), errors)
    {api_proxy, errors} = validate_api_proxy(Map.get(map, "api_proxy"), errors)

    description = normalize_string(Map.get(map, "description"))
    vendor = normalize_string(Map.get(map, "vendor"))
    source = normalize_map(Map.get(map, "source")) || %{}

    if errors == [] do
      put_mobile_view(
        %__MODULE__{
          id: id,
          name: name,
          version: version,
          description: description,
          vendor: vendor,
          renderer: renderer,
          data_frames: data_frames,
          capabilities: capabilities,
          settings_schema: settings_schema,
          source: source,
          api_proxy: api_proxy,
          schema_version: schema_version || 1
        },
        map
      )
    else
      {:error, Enum.reverse(errors)}
    end
  end

  def from_map(_), do: {:error, ["manifest must be an object"]}

  # Checked last: a mobile view refers to the frames, settings and capabilities above.
  defp put_mobile_view(manifest, %{"mobile_view" => view}) do
    case MobileView.validate(view, manifest) do
      [] -> {:ok, %{manifest | mobile_view: view}}
      errors -> {:error, errors}
    end
  end

  defp put_mobile_view(manifest, _map), do: {:ok, manifest}

  defp validate_json_size(json) when byte_size(json) > @max_json_bytes do
    {:error, ["manifest json exceeds maximum size"]}
  end

  defp validate_json_size(_json), do: :ok

  defp validate_root_keys(map, errors) do
    allowed = ~w(
      schema_version id name version description vendor renderer data_frames
      capabilities settings_schema source api_proxy mobile_view
    )

    validate_keys(map, allowed, "manifest", errors)
  end

  defp validate_renderer(nil, errors), do: {nil, ["missing required field: renderer" | errors]}

  defp validate_renderer(value, errors) when is_map(value) do
    renderer = stringify_keys(value)

    errors =
      renderer
      |> validate_keys(
        ~w(kind interface_version artifact sha256 entrypoint exports trust),
        "renderer",
        errors
      )
      |> validate_allowed_string(renderer, "kind", @allowed_renderer_kinds, "renderer.kind")
      |> validate_allowed_string(
        renderer,
        "interface_version",
        @allowed_interface_versions,
        "renderer.interface_version"
      )

    {artifact, errors} = required_string(renderer, "artifact", errors, "renderer.artifact")
    {sha256, errors} = required_string(renderer, "sha256", errors, "renderer.sha256")
    errors = validate_sha256(sha256, errors)
    errors = validate_renderer_interface_pair(renderer, errors)
    {trust, errors} = validate_renderer_trust(renderer, errors)
    {entrypoint, errors} = optional_string(renderer, "entrypoint", errors, "renderer.entrypoint")
    {exports, errors} = optional_string_list(renderer, "exports", errors, "renderer.exports")

    normalized = %{
      "kind" => Map.get(renderer, "kind"),
      "interface_version" => Map.get(renderer, "interface_version"),
      "artifact" => artifact,
      "sha256" => sha256
    }

    normalized =
      normalized
      |> maybe_put("entrypoint", entrypoint)
      |> maybe_put("exports", exports)
      |> maybe_put("trust", trust)

    {normalized, errors}
  end

  defp validate_renderer(_value, errors), do: {nil, ["renderer must be an object" | errors]}

  defp validate_renderer_interface_pair(
         %{"kind" => "browser_wasm", "interface_version" => "dashboard-wasm-v1"},
         errors
       ),
       do: errors

  defp validate_renderer_interface_pair(
         %{"kind" => "browser_module", "interface_version" => "dashboard-browser-module-v1"},
         errors
       ),
       do: errors

  defp validate_renderer_interface_pair(
         %{"kind" => "built_in", "interface_version" => "dashboard-built-in-v1"},
         errors
       ),
       do: errors

  defp validate_renderer_interface_pair(
         %{"kind" => kind, "interface_version" => interface},
         errors
       )
       when is_binary(kind) and is_binary(interface) do
    ["renderer.interface_version #{interface} is not valid for renderer.kind #{kind}" | errors]
  end

  defp validate_renderer_interface_pair(_renderer, errors), do: errors

  defp validate_renderer_trust(%{"kind" => "browser_module"} = renderer, errors) do
    case Map.get(renderer, "trust") do
      "trusted" ->
        {"trusted", errors}

      nil ->
        {nil, ["renderer.trust must be trusted for browser_module renderers" | errors]}

      value ->
        {nil,
         ["renderer.trust must be trusted for browser_module renderers (got #{value})" | errors]}
    end
  end

  defp validate_renderer_trust(%{"kind" => kind, "trust" => trust}, errors)
       when kind != "built_in" and not is_nil(trust) do
    {nil, ["renderer.trust is only supported for browser_module and built_in renderers" | errors]}
  end

  defp validate_renderer_trust(%{"kind" => "built_in", "trust" => trust}, errors)
       when trust in [nil, "first_party"] do
    {trust, errors}
  end

  defp validate_renderer_trust(%{"kind" => "built_in", "trust" => value}, errors) do
    {nil, ["renderer.trust must be first_party for built_in renderers (got #{value})" | errors]}
  end

  defp validate_renderer_trust(_renderer, errors), do: {nil, errors}

  defp validate_data_frames(nil, errors),
    do: {[], ["missing required field: data_frames" | errors]}

  defp validate_data_frames([], errors), do: {[], errors}

  defp validate_data_frames(value, errors) when is_list(value) do
    {frames, errors} =
      value
      |> Enum.with_index()
      |> Enum.reduce({[], errors}, fn {frame, index}, {frames, acc} ->
        case validate_data_frame(frame, index, acc) do
          {nil, acc} -> {frames, acc}
          {frame, acc} -> {[frame | frames], acc}
        end
      end)

    frames = Enum.reverse(frames)
    errors = validate_unique_frame_ids(frames, errors)
    {frames, errors}
  end

  defp validate_data_frames(_value, errors) do
    {[], ["data_frames must be a list" | errors]}
  end

  defp validate_data_frame(value, index, errors) when is_map(value) do
    frame = stringify_keys(value)
    path = "data_frames[#{index}]"

    errors =
      frame
      |> validate_keys(
        ~w(id query encoding required limit refresh_interval_ms fields coordinates),
        path,
        errors
      )
      |> validate_allowed_string(frame, "encoding", @allowed_encodings, "#{path}.encoding")

    {id, errors} = required_string(frame, "id", errors, "#{path}.id")
    {query, errors} = required_string(frame, "query", errors, "#{path}.query")
    {limit, errors} = optional_positive_int(Map.get(frame, "limit"), "#{path}.limit", errors)

    {refresh_interval_ms, errors} =
      optional_positive_int(
        Map.get(frame, "refresh_interval_ms"),
        "#{path}.refresh_interval_ms",
        errors
      )

    {fields, errors} = optional_string_list(frame, "fields", errors, "#{path}.fields")
    {coordinates, errors} = validate_coordinates(Map.get(frame, "coordinates"), path, errors)

    required =
      case Map.get(frame, "required") do
        nil -> true
        value when is_boolean(value) -> value
        _ -> true
      end

    errors =
      if Map.has_key?(frame, "required") and not is_boolean(Map.get(frame, "required")) do
        ["#{path}.required must be a boolean" | errors]
      else
        errors
      end

    normalized =
      %{
        "id" => id,
        "query" => query,
        "encoding" => Map.get(frame, "encoding"),
        "required" => required
      }
      |> maybe_put("limit", limit)
      |> maybe_put("refresh_interval_ms", clamp_refresh_interval(refresh_interval_ms))
      |> maybe_put("fields", fields)
      |> maybe_put("coordinates", coordinates)

    {normalized, errors}
  end

  defp validate_data_frame(_value, index, errors) do
    {nil, ["data_frames[#{index}] must be an object" | errors]}
  end

  defp validate_coordinates(nil, _path, errors), do: {nil, errors}

  defp validate_coordinates(value, path, errors) when is_map(value) do
    coordinates = stringify_keys(value)

    errors =
      validate_keys(coordinates, ~w(latitude longitude geometry), "#{path}.coordinates", errors)

    coordinate_fields =
      coordinates
      |> Map.take(["latitude", "longitude", "geometry"])
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        value = normalize_string(value)
        if value, do: Map.put(acc, key, value), else: acc
      end)

    errors =
      if map_size(coordinate_fields) == 0 do
        ["#{path}.coordinates must include latitude/longitude or geometry field names" | errors]
      else
        errors
      end

    {coordinate_fields, errors}
  end

  defp validate_coordinates(_value, path, errors) do
    {nil, ["#{path}.coordinates must be an object" | errors]}
  end

  defp validate_capabilities(nil, errors),
    do: {[], ["missing required field: capabilities" | errors]}

  defp validate_capabilities(value, errors) when is_list(value) and value != [] do
    capabilities =
      value
      |> Enum.map(&normalize_string/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    errors =
      cond do
        capabilities == [] ->
          ["capabilities must be a non-empty list of strings" | errors]

        length(capabilities) != length(value) ->
          ["capabilities must contain only non-empty strings" | errors]

        true ->
          unsupported = Enum.reject(capabilities, &(&1 in @allowed_capabilities))

          case unsupported do
            [] ->
              errors

            _ ->
              [
                "capabilities contain unsupported values: #{Enum.join(unsupported, ", ")}"
                | errors
              ]
          end
      end

    {capabilities, errors}
  end

  defp validate_capabilities(_value, errors) do
    {[], ["capabilities must be a non-empty list of strings" | errors]}
  end

  defp validate_settings_schema(nil, errors), do: {%{}, errors}

  defp validate_settings_schema(value, errors) when is_map(value) do
    schema = stringify_keys(value)

    case ConfigSchema.validate_schema(schema) do
      :ok -> {schema, errors}
      {:error, schema_errors} -> {schema, Enum.reduce(schema_errors, errors, &[&1 | &2])}
    end
  end

  defp validate_settings_schema(_value, errors) do
    {%{}, ["settings_schema must be an object" | errors]}
  end

  defp validate_api_proxy(nil, errors), do: {nil, errors}

  defp validate_api_proxy(value, errors) when is_map(value) do
    proxy = stringify_keys(value)
    errors = validate_keys(proxy, ~w(allowed_hosts auth routes), "api_proxy", errors)
    {allowed_hosts, errors} = validate_proxy_hosts(Map.get(proxy, "allowed_hosts"), errors)
    {auth, errors} = validate_proxy_auth(Map.get(proxy, "auth"), errors)
    {routes, errors} = validate_proxy_routes(Map.get(proxy, "routes"), errors)

    errors =
      if is_nil(Map.get(auth || %{}, "integration")) and allowed_hosts == [] do
        [
          "api_proxy.allowed_hosts must be non-empty unless api_proxy.auth.integration is set"
          | errors
        ]
      else
        errors
      end

    normalized =
      %{}
      |> maybe_put("allowed_hosts", allowed_hosts)
      |> maybe_put("auth", auth)
      |> maybe_put("routes", routes)

    {normalized, errors}
  end

  defp validate_api_proxy(_value, errors) do
    {nil, ["api_proxy must be an object" | errors]}
  end

  defp validate_proxy_hosts(nil, errors), do: {[], errors}

  defp validate_proxy_hosts(hosts, errors) when is_list(hosts) do
    errors =
      if length(hosts) > @max_proxy_hosts do
        ["api_proxy.allowed_hosts exceeds maximum of #{@max_proxy_hosts} hosts" | errors]
      else
        errors
      end

    {normalized, errors} =
      hosts
      |> Enum.with_index()
      |> Enum.reduce({[], errors}, fn {raw, idx}, {acc, errs} ->
        case normalize_string(raw) do
          host when is_binary(host) ->
            down = String.downcase(host)

            if Regex.match?(@proxy_host_pattern, down) and not ipv4_literal?(down) do
              {[down | acc], errs}
            else
              {acc, ["api_proxy.allowed_hosts[#{idx}] must be a valid DNS hostname" | errs]}
            end

          _ ->
            {acc, ["api_proxy.allowed_hosts[#{idx}] must be a non-empty hostname" | errs]}
        end
      end)

    {normalized |> Enum.reverse() |> Enum.uniq(), errors}
  end

  defp validate_proxy_hosts(_hosts, errors) do
    {[], ["api_proxy.allowed_hosts must be a list of hostnames" | errors]}
  end

  defp ipv4_literal?(host) do
    match?({:ok, _}, :inet.parse_ipv4strict_address(String.to_charlist(host)))
  end

  defp validate_proxy_auth(nil, errors), do: {%{"type" => "bearer"}, errors}

  defp validate_proxy_auth(value, errors) when is_map(value) do
    auth = stringify_keys(value)

    errors =
      validate_keys(
        auth,
        ~w(type header prefix credential_setting base_url_setting integration),
        "api_proxy.auth",
        errors
      )

    type = normalize_string(Map.get(auth, "type")) || "bearer"

    errors =
      if type in @allowed_proxy_auth_types do
        errors
      else
        [
          "api_proxy.auth.type must be one of: #{Enum.join(@allowed_proxy_auth_types, ", ")} (got #{type})"
          | errors
        ]
      end

    {header, errors} = validate_proxy_auth_header(type, Map.get(auth, "header"), errors)
    {prefix, errors} = validate_proxy_auth_prefix(type, Map.get(auth, "prefix"), errors)

    {credential_setting, errors} =
      validate_proxy_setting_key(
        Map.get(auth, "credential_setting"),
        "api_proxy.auth.credential_setting",
        errors
      )

    {base_url_setting, errors} =
      validate_proxy_setting_key(
        Map.get(auth, "base_url_setting"),
        "api_proxy.auth.base_url_setting",
        errors
      )

    {integration, errors} = validate_proxy_integration(Map.get(auth, "integration"), errors)

    normalized =
      %{"type" => type}
      |> maybe_put("header", header)
      |> maybe_put("prefix", prefix)
      |> maybe_put("credential_setting", credential_setting)
      |> maybe_put("base_url_setting", base_url_setting)
      |> maybe_put("integration", integration)

    {normalized, errors}
  end

  defp validate_proxy_auth(_value, errors) do
    {nil, ["api_proxy.auth must be an object" | errors]}
  end

  defp validate_proxy_auth_header("none", nil, errors), do: {nil, errors}
  defp validate_proxy_auth_header("bearer", nil, errors), do: {"authorization", errors}

  defp validate_proxy_auth_header("header", nil, errors) do
    {nil, ["api_proxy.auth.header is required when api_proxy.auth.type is header" | errors]}
  end

  defp validate_proxy_auth_header(_type, raw, errors) when is_binary(raw) do
    down = raw |> String.trim() |> String.downcase()

    cond do
      not Regex.match?(@proxy_header_pattern, down) ->
        {nil, ["api_proxy.auth.header must be a valid HTTP header name" | errors]}

      MapSet.member?(@forbidden_proxy_headers, down) ->
        {nil, ["api_proxy.auth.header #{down} is forbidden" | errors]}

      true ->
        {down, errors}
    end
  end

  defp validate_proxy_auth_header(_type, _raw, errors) do
    {nil, ["api_proxy.auth.header must be a string" | errors]}
  end

  defp validate_proxy_auth_prefix("bearer", nil, errors), do: {"Bearer ", errors}
  defp validate_proxy_auth_prefix(_type, nil, errors), do: {nil, errors}

  defp validate_proxy_auth_prefix(_type, raw, errors) when is_binary(raw) do
    if String.length(raw) <= 32 and not Regex.match?(~r/[\x00-\x1F\x7F]/, raw) do
      {raw, errors}
    else
      {nil, ["api_proxy.auth.prefix must be at most 32 printable characters" | errors]}
    end
  end

  defp validate_proxy_auth_prefix(_type, _raw, errors) do
    {nil, ["api_proxy.auth.prefix must be a string" | errors]}
  end

  defp validate_proxy_setting_key(nil, _path, errors), do: {nil, errors}

  defp validate_proxy_setting_key(raw, path, errors) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Regex.match?(@proxy_setting_key_pattern, trimmed) do
      {trimmed, errors}
    else
      {nil, ["#{path} must match ^[a-z][a-z0-9_]{0,63}$" | errors]}
    end
  end

  defp validate_proxy_setting_key(_raw, path, errors) do
    {nil, ["#{path} must be a string" | errors]}
  end

  defp validate_proxy_integration(nil, errors), do: {nil, errors}

  defp validate_proxy_integration(raw, errors) when is_binary(raw) do
    trimmed = raw |> String.trim() |> String.downcase()

    if trimmed in @allowed_proxy_integrations do
      {trimmed, errors}
    else
      {nil,
       [
         "api_proxy.auth.integration must be one of: #{Enum.join(@allowed_proxy_integrations, ", ")} (got #{trimmed})"
         | errors
       ]}
    end
  end

  defp validate_proxy_integration(_raw, errors) do
    {nil, ["api_proxy.auth.integration must be a string" | errors]}
  end

  defp validate_proxy_routes(routes, errors) when is_list(routes) and routes != [] do
    errors =
      if length(routes) > @max_proxy_routes do
        ["api_proxy.routes exceeds maximum of #{@max_proxy_routes} routes" | errors]
      else
        errors
      end

    {normalized, errors} =
      routes
      |> Enum.with_index()
      |> Enum.reduce({[], errors}, fn {route, idx}, {acc, errs} ->
        case validate_proxy_route(route, idx, errs) do
          {nil, next_errs} -> {acc, next_errs}
          {valid, next_errs} -> {[valid | acc], next_errs}
        end
      end)

    {Enum.reverse(normalized), errors}
  end

  defp validate_proxy_routes(_routes, errors) do
    {[], ["api_proxy.routes must be a non-empty list" | errors]}
  end

  defp validate_proxy_route(value, idx, errors) when is_map(value) do
    route = stringify_keys(value)
    path_label = "api_proxy.routes[#{idx}]"
    errors = validate_keys(route, ~w(method path permission params), path_label, errors)

    {method, errors} = required_string(route, "method", errors, "#{path_label}.method")
    method_up = if is_binary(method), do: String.upcase(method)

    errors =
      if is_binary(method_up) and method_up not in @allowed_proxy_methods do
        [
          "#{path_label}.method must be one of: #{Enum.join(@allowed_proxy_methods, ", ")} (got #{method_up})"
          | errors
        ]
      else
        errors
      end

    {route_path, errors} = required_string(route, "path", errors, "#{path_label}.path")
    {param_names, errors} = validate_proxy_route_path(route_path, "#{path_label}.path", errors)

    {permission, errors} =
      required_string(route, "permission", errors, "#{path_label}.permission")

    errors =
      if is_binary(permission) and not Regex.match?(@proxy_permission_pattern, permission) do
        ["#{path_label}.permission must be a valid permission identifier" | errors]
      else
        errors
      end

    {params, errors} =
      validate_proxy_route_params(
        Map.get(route, "params"),
        param_names,
        "#{path_label}.params",
        errors
      )

    normalized =
      %{}
      |> maybe_put("method", method_up)
      |> maybe_put("path", route_path)
      |> maybe_put("permission", permission)
      |> maybe_put("params", params)

    {normalized, errors}
  end

  defp validate_proxy_route(_value, idx, errors) do
    {nil, ["api_proxy.routes[#{idx}] must be an object" | errors]}
  end

  defp validate_proxy_route_path(nil, _label, errors), do: {[], errors}

  defp validate_proxy_route_path(route_path, label, errors) when is_binary(route_path) do
    cond do
      not String.starts_with?(route_path, "/") ->
        {[], ["#{label} must start with /" | errors]}

      String.contains?(route_path, ["..", "?", "#", "%", "\\", "\0", "\r", "\n", " "]) ->
        {[], ["#{label} contains forbidden characters" | errors]}

      true ->
        segments = route_path |> String.trim_leading("/") |> String.split("/")
        validate_proxy_route_segments(segments, label, errors)
    end
  end

  defp validate_proxy_route_segments([""], label, errors) do
    {[], ["#{label} must contain at least one path segment" | errors]}
  end

  defp validate_proxy_route_segments(segments, label, errors) do
    {param_names, errors} =
      Enum.reduce(segments, {[], errors}, fn seg, {params, errs} ->
        cond do
          seg == "" or seg in [".", ".."] ->
            {params, ["#{label} contains an empty or traversal segment" | errs]}

          Regex.match?(@proxy_param_segment_pattern, seg) ->
            [_, name] = Regex.run(@proxy_param_segment_pattern, seg)
            {[name | params], errs}

          Regex.match?(@proxy_literal_segment_pattern, seg) ->
            {params, errs}

          true ->
            {params, ["#{label} contains invalid segment #{inspect(seg)}" | errs]}
        end
      end)

    unique_params = Enum.uniq(param_names)

    errors =
      if length(unique_params) == length(param_names) do
        errors
      else
        ["#{label} contains duplicate path parameters" | errors]
      end

    {Enum.reverse(unique_params), errors}
  end

  defp validate_proxy_route_params(nil, _param_names, _label, errors), do: {%{}, errors}

  defp validate_proxy_route_params(params, param_names, label, errors) when is_map(params) do
    params = stringify_keys(params)

    Enum.reduce(params, {%{}, errors}, fn {key, raw_type}, {acc, errs} ->
      type = normalize_string(raw_type)

      cond do
        key not in param_names ->
          {acc, ["#{label}.#{key} does not match any path parameter" | errs]}

        type not in @allowed_proxy_param_types ->
          {acc,
           [
             "#{label}.#{key} must be one of: #{Enum.join(@allowed_proxy_param_types, ", ")} (got #{inspect(raw_type)})"
             | errs
           ]}

        true ->
          {Map.put(acc, key, type), errs}
      end
    end)
  end

  defp validate_proxy_route_params(_params, _param_names, label, errors) do
    {%{}, ["#{label} must be an object" | errors]}
  end

  defp validate_unique_frame_ids(frames, errors) do
    ids = Enum.map(frames, &Map.get(&1, "id"))

    case ids -- Enum.uniq(ids) do
      [] ->
        errors

      duplicates ->
        ["data_frames contain duplicate ids: #{Enum.join(Enum.uniq(duplicates), ", ")}" | errors]
    end
  end

  defp validate_allowed_string(errors, map, key, allowed, path) do
    case Map.get(map, key) do
      value when is_binary(value) ->
        if value in allowed do
          errors
        else
          ["#{path} must be one of: #{Enum.join(allowed, ", ")} (got #{value})" | errors]
        end

      nil ->
        ["#{path} is required" | errors]

      _ ->
        ["#{path} must be a string" | errors]
    end
  end

  defp validate_sha256(nil, errors), do: errors

  defp validate_sha256(value, errors) do
    if Regex.match?(~r/^[a-fA-F0-9]{64}$/, value) do
      errors
    else
      ["renderer.sha256 must be a 64-character hex digest" | errors]
    end
  end

  defp validate_id(nil, errors), do: errors

  defp validate_id(value, errors) do
    if Regex.match?(@id_pattern, value) do
      errors
    else
      ["id must match #{@id_pattern_source}" | errors]
    end
  end

  defp validate_semver(nil, errors), do: errors

  defp validate_semver(version, errors) do
    case Version.parse(version) do
      {:ok, _} -> errors
      :error -> ["version must be a valid semver string" | errors]
    end
  end

  defp validate_keys(map, allowed, path, errors) do
    unknown =
      map
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 in allowed))

    case unknown do
      [] -> errors
      _ -> ["#{path} contains unsupported keys: #{Enum.join(unknown, ", ")}" | errors]
    end
  end

  defp required_string(map, key, errors, path \\ nil) do
    path = path || key

    case Map.get(map, key) do
      value when is_binary(value) ->
        value = String.trim(value)

        if value == "" do
          {nil, ["#{path} must be a non-empty string" | errors]}
        else
          {value, errors}
        end

      nil ->
        {nil, ["missing required field: #{path}" | errors]}

      _ ->
        {nil, ["#{path} must be a non-empty string" | errors]}
    end
  end

  defp optional_string(map, key, errors, path) do
    case Map.get(map, key) do
      nil ->
        {nil, errors}

      value when is_binary(value) ->
        value = String.trim(value)
        {if(value == "", do: nil, else: value), errors}

      _ ->
        {nil, ["#{path} must be a string" | errors]}
    end
  end

  defp optional_string_list(map, key, errors, path) do
    case Map.get(map, key) do
      nil ->
        {nil, errors}

      value when is_list(value) ->
        normalized = Enum.map(value, &normalize_string/1)

        if Enum.all?(normalized, &is_binary/1) do
          {normalized, errors}
        else
          {nil, ["#{path} must be a list of non-empty strings" | errors]}
        end

      _ ->
        {nil, ["#{path} must be a list of strings" | errors]}
    end
  end

  defp optional_positive_int(nil, _key, errors), do: {nil, errors}

  defp optional_positive_int(value, _key, errors) when is_integer(value) and value > 0 do
    {value, errors}
  end

  defp optional_positive_int(value, key, errors) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} when int > 0 -> {int, errors}
      _ -> {nil, ["#{key} must be a positive integer" | errors]}
    end
  end

  defp optional_positive_int(_value, key, errors) do
    {nil, ["#{key} must be a positive integer" | errors]}
  end

  # A frame may ask to be refreshed faster or slower than the host default, but
  # never faster than once a second or slower than once a minute.
  defp clamp_refresh_interval(nil), do: nil

  defp clamp_refresh_interval(ms) when is_integer(ms),
    do: ms |> max(@min_frame_refresh_interval_ms) |> min(@max_frame_refresh_interval_ms)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end

  defp normalize_map(value) when is_map(value), do: stringify_keys(value)
  defp normalize_map(_), do: nil

  defp normalize_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp normalize_string(_), do: nil
end
