defmodule ServiceRadar.Edge.NatsLeafConfigGenerator do
  @moduledoc """
  Generates NATS leaf server configuration files.

  Configuration is based on the template at `build/packaging/nats/config/nats-leaf.conf`
  and includes:

  - Server name based on edge site slug
  - Local listener for collector connections (mTLS)
  - JetStream with a unique per-site domain for local buffering
  - Leaf node connection to SaaS NATS cluster (mTLS) with One-Path export denies

  ## Certificate Paths

  The generated config uses standard paths:
  - `/etc/nats/certs/nats-server.pem` - Server certificate for local clients
  - `/etc/nats/certs/nats-server-key.pem` - Server private key
  - `/etc/nats/certs/nats-leaf.pem` - Leaf certificate for upstream
  - `/etc/nats/certs/nats-leaf-key.pem` - Leaf private key
  - `/etc/nats/certs/ca-chain.pem` - CA certificate chain
  - `/etc/nats/creds/account.creds` - NATS account credentials
  """

  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.Gnmi.DesiredStateBucket

  @default_addon_store_dir "/var/lib/serviceradar/addons/nats-leaf/jetstream"
  @default_monitor_listen "127.0.0.1:8222"
  @default_lame_duck_duration "30s"
  @default_lame_duck_grace_period "5s"
  @default_creds_file "/etc/nats/creds/account.creds"
  @positive_size_regex ~r/\A([1-9][0-9]*)(?:[KMGTPkmgtp]i?[Bb]?|[Bb])?\z/
  @duration_regex ~r/\A([0-9]+)(ms|s|m|h)\z/
  @min_lame_duck_ms 30_000
  @loopback_hosts ["127.0.0.1", "::1", "localhost"]

  @doc """
  Generates the NATS leaf configuration for an edge site.

  ## Parameters

  - `edge_site` - The EdgeSite record
  - `leaf_server` - The NatsLeafServer record
  - `opts` - Additional options

  ## Options

  - `:local_listen` - Override local listen address (default from leaf_server)
  - `:jetstream_max_memory` - JetStream memory limit (default: "1G")
  - `:jetstream_max_file` - JetStream file limit (default: "10G")
  - `:debug` - Enable debug logging (default: false)
  - `:with_credentials` - reference `/etc/nats/creds/account.creds` in the
    leaf remote (default: false; set only when the bundle ships minted creds)
  - `:direct_leaf_identities` - assignment-scoped identities and their derived
    subject scopes to render as local NATS authorization users
  - `:mqtt` - opt-in native NATS MQTT 3.1.1 listener map (`enabled`, `port`,
    `tls`, `allow_insecure_plaintext`, `cert_file`, `key_file`, `ca_file`).
    Disabled by default. The leaf has no authorization callout, so a TLS
    listener requires verified client certificates mapped to local
    authorization users (`verify_and_map`); plaintext is refused unless
    `allow_insecure_plaintext: true` is set.

  ## Returns

  The NATS configuration file content as a string.
  """
  @spec generate_config(map(), map(), keyword()) :: String.t()
  def generate_config(edge_site, leaf_server, opts \\ []) do
    local_listen = Keyword.get(opts, :local_listen, leaf_server.local_listen || "0.0.0.0:4222")
    jetstream_max_memory = Keyword.get(opts, :jetstream_max_memory, "1G")
    jetstream_max_file = Keyword.get(opts, :jetstream_max_file, "10G")
    debug = Keyword.get(opts, :debug, false)
    credentials_line = render_credentials_line(Keyword.get(opts, :with_credentials, false))

    require_hybrid_kex = Application.get_env(:serviceradar, :nats_leaf_require_hybrid_kex, true)

    direct_leaf_authorization =
      opts
      |> Keyword.get(:direct_leaf_identities, [])
      |> render_direct_leaf_authorization()

    server_name = "nats-#{edge_site.slug}"
    managed_root = Keyword.get(opts, :managed_component_id)

    domain = jetstream_domain(edge_site)

    deny_exports =
      nats_strings(ManagedComponentNatsPermissions.raw_telemetry_subjects())

    local_listen = if managed_root, do: "0.0.0.0:4222", else: local_listen

    local_tls =
      if managed_root,
        do: "/etc/serviceradar/managed-components/#{managed_root}/current/local_server"

    upstream_tls =
      if managed_root,
        do: "/etc/serviceradar/managed-components/#{managed_root}/current/upstream_client"

    mqtt_opts = Keyword.get(opts, :mqtt) || Map.get(leaf_server, :mqtt)
    mqtt_block = render_mqtt_listener(mqtt_opts, local_tls)

    """
    # NATS Leaf Server Configuration
    # Generated for EdgeSite: #{edge_site.name} (#{edge_site.slug})
    # Generated at: #{DateTime.to_iso8601(DateTime.utc_now())}

    server_name: #{server_name}
    logfile: "/var/log/nats/nats.log"
    debug: #{debug}

    # Listen for local clients (collectors)
    listen: #{local_listen}

    # Enable mTLS for local client communication
    tls {
        cert_file: #{nats_string(if local_tls, do: local_tls <> "/component.pem", else: "/etc/nats/certs/nats-server.pem")}
        key_file: #{nats_string(if local_tls, do: local_tls <> "/component-key.pem", else: "/etc/nats/certs/nats-server-key.pem")}
        ca_file: #{nats_string(if local_tls, do: local_tls <> "/root.pem", else: "/etc/nats/certs/ca-chain.pem")}
        #{if managed_root, do: "verify: true", else: "verify_and_map: true"}
    }

    #{direct_leaf_authorization}
    #{if managed_root, do: "include ../serviceradar/managed-components/#{managed_root}/local-auth.conf", else: ""}

    # Enable JetStream for local buffering during WAN outages
    jetstream {
        store_dir: /var/lib/nats/jetstream
        max_memory_store: #{jetstream_max_memory}
        max_file_store: #{jetstream_max_file}
        domain: #{domain}
    }
    #{mqtt_block}

    # Leaf Node configuration to connect to the SaaS NATS cluster
    leafnodes {
        remotes = [
            {
                url: "#{leaf_server.upstream_url}"
                #{if managed_root, do: "account: \"EDGE\"", else: ""}
    #{credentials_line}
                # One-Path isolation: keep raw telemetry in the leaf's JetStream
                # domain so the hub sources it instead of receiving duplicates.
                deny_exports: #{deny_exports}

                # mTLS configuration for leaf-to-SaaS connection
                tls {
                    cert_file: #{nats_string(if upstream_tls, do: upstream_tls <> "/component.pem", else: "/etc/nats/certs/nats-leaf.pem")}
                    key_file: #{nats_string(if upstream_tls, do: upstream_tls <> "/component-key.pem", else: "/etc/nats/certs/nats-leaf-key.pem")}
                    ca_file: #{nats_string(if upstream_tls, do: upstream_tls <> "/root.pem", else: "/etc/nats/certs/ca-chain.pem")}
    #{render_upstream_hybrid_kex(require_hybrid_kex)}
                }
            }
        ]
    }
    """
  end

  @doc """
  Compiles a structured JSON-serializable configuration map for the `nats-leaf`
  native add-on (`config.schema.json`).

  Infrastructure credentials (`creds_content`, `local_tls.key_pem`,
  `upstream_tls.key_pem`) are intended strictly for delivery over the agent's
  mTLS `ControlStream` and must never be stored in CNPG user-credential tables.

  Returns `{:ok, config}` or `{:error, {code, message}}` with secret material
  never echoed in error text.
  """
  @spec compile_addon_config(map(), map(), keyword()) ::
          {:ok, map()} | {:error, {atom(), String.t()}}
  def compile_addon_config(edge_site, leaf_server, opts \\ [])

  def compile_addon_config(edge_site, leaf_server, opts)
      when is_map(edge_site) and is_map(leaf_server) and is_list(opts) do
    with {:ok, domain} <- fetch_jetstream_domain(edge_site),
         {:ok, server_name} <- fetch_server_name(edge_site),
         {:ok, upstream_url} <- fetch_upstream_url(leaf_server),
         {:ok, max_memory} <-
           validate_positive_size(
             Keyword.get(opts, :jetstream_max_memory, "1G"),
             :jetstream_max_memory
           ),
         {:ok, max_file} <-
           validate_positive_size(
             Keyword.get(opts, :jetstream_max_file, "10G"),
             :jetstream_max_file
           ),
         {:ok, monitor_listen} <-
           validate_monitor_listen(
             Keyword.get(opts, :monitor_listen, @default_monitor_listen),
             Keyword.get(opts, :allow_non_loopback_monitor, false)
           ),
         {:ok, lame_duck_duration, lame_duck_ms} <-
           validate_lame_duck_duration(
             Keyword.get(opts, :lame_duck_duration, @default_lame_duck_duration)
           ),
         {:ok, lame_duck_grace_period} <-
           validate_lame_duck_grace_period(
             Keyword.get(opts, :lame_duck_grace_period, @default_lame_duck_grace_period),
             lame_duck_ms
           ),
         {:ok, store_dir} <-
           validate_store_dir(Keyword.get(opts, :store_dir, @default_addon_store_dir)),
         managed_root = Keyword.get(opts, :managed_component_id),
         local_tls_dir = managed_tls_dir(managed_root, "local_server"),
         upstream_tls_dir = managed_tls_dir(managed_root, "upstream_client"),
         {:ok, local_tls} <-
           compile_tls_block(
             Keyword.get(opts, :local_tls),
             default_local_tls_paths(local_tls_dir),
             :local_tls
           ),
         {:ok, upstream_tls} <-
           compile_tls_block(
             Keyword.get(opts, :upstream_tls),
             default_upstream_tls_paths(upstream_tls_dir),
             :upstream_tls
           ),
         {:ok, mqtt} <-
           compile_mqtt_block(
             Keyword.get(opts, :mqtt) || map_value(leaf_server, :mqtt),
             local_tls_dir
           ),
         {:ok, creds_fields} <- compile_creds_fields(opts),
         direct_leaf_identities =
           opts
           |> Keyword.get(:direct_leaf_identities, [])
           |> normalize_direct_leaf_identities(),
         {:ok, local_auth_file} <-
           compile_local_auth_file(opts, managed_root, direct_leaf_identities) do
      local_listen =
        if managed_root do
          Keyword.get(opts, :local_listen, "0.0.0.0:4222")
        else
          Keyword.get(
            opts,
            :local_listen,
            map_value(leaf_server, :local_listen) || "0.0.0.0:4222"
          )
        end

      require_hybrid_kex =
        Keyword.get(
          opts,
          :require_hybrid_kex,
          Application.get_env(:serviceradar, :nats_leaf_require_hybrid_kex, true)
        )

      allow_non_loopback_monitor = Keyword.get(opts, :allow_non_loopback_monitor, false) == true

      verify_and_map =
        Keyword.get(opts, :verify_and_map, is_nil(managed_root) and is_nil(local_auth_file)) ==
          true

      account = Keyword.get(opts, :account, if(managed_root, do: "EDGE"))

      base =
        %{
          "server_name" => server_name,
          "jetstream_domain" => domain,
          "store_dir" => store_dir,
          "local_listen" => local_listen,
          "monitor_listen" => monitor_listen,
          "upstream_url" => upstream_url,
          "jetstream_max_memory" => max_memory,
          "jetstream_max_file" => max_file,
          "deny_exports" => ManagedComponentNatsPermissions.raw_telemetry_subjects(),
          "lame_duck_duration" => lame_duck_duration,
          "lame_duck_grace_period" => lame_duck_grace_period,
          "debug" => Keyword.get(opts, :debug, false) == true,
          "verify_and_map" => verify_and_map,
          "require_hybrid_kex" => require_hybrid_kex != false,
          "local_tls" => local_tls,
          "upstream_tls" => upstream_tls
        }
        |> Map.merge(creds_fields)
        |> maybe_put_true("allow_non_loopback_monitor", allow_non_loopback_monitor)
        |> maybe_put_present("account", account)
        |> maybe_put_present("local_auth_file", local_auth_file)
        |> maybe_put_non_empty_list("direct_leaf_identities", direct_leaf_identities)
        |> maybe_put_present("mqtt", mqtt)

      {:ok, base}
    end
  end

  def compile_addon_config(_edge_site, _leaf_server, _opts) do
    {:error, {:invalid_input, "edge_site and leaf_server must be maps"}}
  end

  @doc """
  Redacts inline infrastructure credential fields (`creds_content`, `*_pem`) from
  a compiled `nats-leaf` add-on config map for safe logging, inspection, or API
  metadata projection.
  """
  @spec redact_addon_config(map()) :: map()
  def redact_addon_config(config) when is_map(config) do
    config
    |> redact_top_level_key("creds_content")
    |> redact_nested_tls("local_tls")
    |> redact_nested_tls("upstream_tls")
  end

  defp redact_top_level_key(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> Map.put(map, key, "[REDACTED]")
      _ -> map
    end
  end

  defp redact_nested_tls(map, tls_key) do
    case Map.get(map, tls_key) do
      tls when is_map(tls) ->
        redacted =
          Enum.reduce(["ca_pem", "cert_pem", "key_pem"], tls, fn field, acc ->
            redact_top_level_key(acc, field)
          end)

        Map.put(map, tls_key, redacted)

      _ ->
        map
    end
  end

  defp managed_tls_dir(nil, _role), do: nil

  defp managed_tls_dir(managed_root, role) when is_binary(managed_root) and managed_root != "",
    do: "/etc/serviceradar/managed-components/#{managed_root}/current/#{role}"

  defp managed_tls_dir(_managed_root, _role), do: nil

  defp default_local_tls_paths(nil) do
    %{
      "cert_file" => "/etc/nats/certs/nats-server.pem",
      "key_file" => "/etc/nats/certs/nats-server-key.pem",
      "ca_file" => "/etc/nats/certs/ca-chain.pem"
    }
  end

  defp default_local_tls_paths(dir) do
    %{
      "cert_file" => dir <> "/component.pem",
      "key_file" => dir <> "/component-key.pem",
      "ca_file" => dir <> "/root.pem"
    }
  end

  defp default_upstream_tls_paths(nil) do
    %{
      "cert_file" => "/etc/nats/certs/nats-leaf.pem",
      "key_file" => "/etc/nats/certs/nats-leaf-key.pem",
      "ca_file" => "/etc/nats/certs/ca-chain.pem"
    }
  end

  defp default_upstream_tls_paths(dir), do: default_local_tls_paths(dir)

  defp fetch_jetstream_domain(edge_site) do
    case map_value(edge_site, :id) do
      id when is_binary(id) and id != "" ->
        {:ok, ManagedComponentNatsPermissions.jetstream_domain(id)}

      _ ->
        {:error,
         {:missing_site_id,
          "edge_site must include a non-empty :id to derive a unique JetStream domain"}}
    end
  end

  defp fetch_server_name(edge_site) do
    case map_value(edge_site, :slug) do
      slug when is_binary(slug) and slug != "" -> {:ok, "nats-#{slug}"}
      _ -> {:error, {:missing_site_slug, "edge_site must include a non-empty :slug"}}
    end
  end

  defp fetch_upstream_url(leaf_server) do
    case map_value(leaf_server, :upstream_url) do
      url when is_binary(url) and url != "" ->
        case URI.parse(url) do
          %URI{scheme: scheme, host: host, userinfo: nil}
          when scheme in ["tls", "nats"] and is_binary(host) and host != "" ->
            {:ok, url}

          _ ->
            {:error,
             {:invalid_upstream_url,
              "upstream_url must be a tls:// or nats:// URL without userinfo"}}
        end

      _ ->
        {:error, {:missing_upstream_url, "leaf_server must include a non-empty :upstream_url"}}
    end
  end

  defp validate_positive_size(value, _field) when is_integer(value) and value > 0,
    do: {:ok, value}

  defp validate_positive_size(value, field) when is_binary(value) do
    trimmed = String.trim(value)

    if Regex.match?(@positive_size_regex, trimmed) do
      {:ok, trimmed}
    else
      {:error, {:"invalid_#{field}", "#{field} must be a finite positive NATS size"}}
    end
  end

  defp validate_positive_size(_value, field) do
    {:error, {:"invalid_#{field}", "#{field} must be a finite positive NATS size"}}
  end

  defp validate_lame_duck_duration(value) do
    case parse_duration_ms(value) do
      {:ok, trimmed, ms} when ms >= @min_lame_duck_ms ->
        {:ok, trimmed, ms}

      _ ->
        {:error,
         {:invalid_lame_duck_duration,
          "lame_duck_duration must be at least 30s (nats-server minimum)"}}
    end
  end

  defp validate_lame_duck_grace_period(value, lame_duck_ms) do
    case parse_duration_ms(value) do
      {:ok, trimmed, ms} when ms >= 0 and ms < lame_duck_ms ->
        {:ok, trimmed}

      {:ok, _trimmed, _ms} ->
        {:error,
         {:invalid_lame_duck_grace_period,
          "lame_duck_grace_period must be less than lame_duck_duration"}}

      :error ->
        {:error,
         {:invalid_lame_duck_grace_period,
          "lame_duck_grace_period must be a non-negative duration string"}}
    end
  end

  defp parse_duration_ms(value) when is_binary(value) do
    trimmed = String.trim(value)

    case Regex.run(@duration_regex, trimmed) do
      [_, num_str, unit] ->
        num = String.to_integer(num_str)
        {:ok, trimmed, num * unit_to_ms(unit)}

      _ ->
        :error
    end
  end

  defp parse_duration_ms(_value), do: :error

  defp unit_to_ms("ms"), do: 1
  defp unit_to_ms("s"), do: 1_000
  defp unit_to_ms("m"), do: 60_000
  defp unit_to_ms("h"), do: 3_600_000

  defp validate_store_dir(value) when is_binary(value) do
    trimmed = String.trim(value)

    if String.starts_with?(trimmed, "/") and not String.contains?(trimmed, "..") do
      {:ok, trimmed}
    else
      {:error, {:invalid_store_dir, "store_dir must be an absolute path without '..'"}}
    end
  end

  defp validate_store_dir(_value) do
    {:error, {:invalid_store_dir, "store_dir must be an absolute path without '..'"}}
  end

  defp validate_monitor_listen(value, allow_non_loopback) when is_binary(value) do
    trimmed = String.trim(value)
    {host, port_str} = split_listen(trimmed)

    with true <- trimmed != "",
         {port, ""} when port in 1..65_535 <- Integer.parse(port_str),
         true <- allow_non_loopback == true or host in @loopback_hosts do
      {:ok, trimmed}
    else
      _ ->
        {:error,
         {:invalid_monitor_listen,
          "monitor_listen must bind to a loopback host:port (e.g. 127.0.0.1:8222)"}}
    end
  end

  defp validate_monitor_listen(_value, _allow_non_loopback) do
    {:error,
     {:invalid_monitor_listen,
      "monitor_listen must bind to a loopback host:port (e.g. 127.0.0.1:8222)"}}
  end

  defp compile_tls_block(nil, defaults, _field), do: {:ok, defaults}

  defp compile_tls_block(tls, _defaults, field) when is_map(tls) do
    pem_fields = [
      {"ca_pem", present_string(map_value(tls, :ca_pem))},
      {"cert_pem", present_string(map_value(tls, :cert_pem))},
      {"key_pem", present_string(map_value(tls, :key_pem))}
    ]

    file_fields = [
      {"ca_file", present_string(map_value(tls, :ca_file))},
      {"cert_file", present_string(map_value(tls, :cert_file))},
      {"key_file", present_string(map_value(tls, :key_file))}
    ]

    has_pem? = Enum.any?(pem_fields, fn {_k, v} -> not is_nil(v) end)
    has_file? = Enum.any?(file_fields, fn {_k, v} -> not is_nil(v) end)

    cond do
      has_pem? and has_file? ->
        {:error,
         {:"invalid_#{field}", "#{field} must not mix inline *_pem fields with *_file paths"}}

      has_pem? ->
        complete_tls_fields(pem_fields, field, "inline PEM")

      has_file? ->
        complete_tls_fields(file_fields, field, "file path")

      true ->
        {:error, {:"invalid_#{field}", "#{field} must supply complete ca/cert/key fields"}}
    end
  end

  defp compile_tls_block(_tls, _defaults, field) do
    {:error, {:"invalid_#{field}", "#{field} must be a map"}}
  end

  defp complete_tls_fields(pairs, field, kind) do
    missing = for {key, nil} <- pairs, do: key

    if missing == [] do
      {:ok, Map.new(pairs)}
    else
      {:error,
       {:"invalid_#{field}",
        "#{field} #{kind} configuration missing required fields: #{Enum.join(missing, ", ")}"}}
    end
  end

  defp compile_creds_fields(opts) do
    creds_content = present_string(Keyword.get(opts, :creds_content))
    creds_file = present_string(Keyword.get(opts, :creds_file))
    with_credentials = Keyword.get(opts, :with_credentials, false) == true

    cond do
      creds_content && creds_file ->
        {:error, {:invalid_credentials, "specify either creds_content or creds_file, not both"}}

      creds_content ->
        {:ok, %{"creds_content" => creds_content}}

      creds_file ->
        {:ok, %{"creds_file" => creds_file}}

      with_credentials ->
        {:ok, %{"creds_file" => @default_creds_file}}

      true ->
        {:ok, %{}}
    end
  end

  defp compile_mqtt_block(nil, _local_tls), do: {:ok, nil}

  defp compile_mqtt_block(mqtt, local_tls) when is_map(mqtt) do
    case normalize_mqtt_config(mqtt, local_tls) do
      {:ok, nil} -> {:ok, nil}
      {:ok, normalized} -> {:ok, normalized}
      {:error, msg} -> {:error, {:invalid_mqtt, msg}}
    end
  end

  defp compile_mqtt_block(_mqtt, _local_tls), do: {:ok, nil}

  defp compile_local_auth_file(opts, managed_root, direct_leaf_identities) do
    raw =
      case Keyword.fetch(opts, :local_auth_file) do
        {:ok, value} ->
          value

        :error when is_binary(managed_root) and managed_root != "" ->
          "/etc/serviceradar/managed-components/#{managed_root}/local-auth.conf"

        :error ->
          nil
      end

    cond do
      is_nil(raw) ->
        {:ok, nil}

      not is_binary(raw) ->
        {:error, {:invalid_local_auth_file, "local_auth_file must be an absolute file path"}}

      true ->
        validate_local_auth_file(raw, direct_leaf_identities)
    end
  end

  defp validate_local_auth_file(path, direct_leaf_identities) do
    cond do
      path == "" or String.trim(path) != path ->
        {:error,
         {:invalid_local_auth_file,
          "local_auth_file must be an absolute path without surrounding whitespace"}}

      String.contains?(path, ["\"", "'", "\n", "\r", "\0"]) or
          Regex.match?(~r/[\x00-\x1f\x7f]/, path) ->
        {:error,
         {:invalid_local_auth_file,
          "local_auth_file must not contain quotes or control characters"}}

      not String.starts_with?(path, "/") ->
        {:error, {:invalid_local_auth_file, "local_auth_file must be an absolute path"}}

      ".." in String.split(path, "/") ->
        {:error, {:invalid_local_auth_file, "local_auth_file must not contain '..'"}}

      direct_leaf_identities != [] ->
        {:error,
         {:invalid_local_auth_file,
          "local_auth_file and direct_leaf_identities cannot both be set"}}

      true ->
        {:ok, path}
    end
  end

  defp normalize_direct_leaf_identities(identities) when is_list(identities) do
    identities
    |> Enum.map(&normalize_direct_leaf_identity/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_direct_leaf_identities(_identities), do: []

  defp present_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_string(_value), do: nil

  defp maybe_put_true(map, key, true), do: Map.put(map, key, true)
  defp maybe_put_true(map, _key, _value), do: map

  defp maybe_put_present(map, _key, nil), do: map
  defp maybe_put_present(map, _key, ""), do: map
  defp maybe_put_present(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_non_empty_list(map, _key, []), do: map
  defp maybe_put_non_empty_list(map, key, list), do: Map.put(map, key, list)

  @doc """
  JetStream mirror configuration for `KV_serviceradar-gnmi-desired` on an edge
  leaf's `edge_<site_id>` JetStream domain, sourced from `$JS.hub.API`.
  """
  @spec gnmi_desired_mirror_config(keyword()) :: map()
  def gnmi_desired_mirror_config(opts \\ []) do
    desired_stream = DesiredStateBucket.stream_name()
    hub_api = "$JS.#{ManagedComponentNatsPermissions.hub_jetstream_domain()}.API"
    max_bytes = Keyword.get(opts, :max_bytes, DesiredStateBucket.default_max_bytes())
    replicas = Keyword.get(opts, :replicas, 1)

    %{
      name: desired_stream,
      description: "Edge leaf mirror of gNMI desired target assignments from hub",
      mirror: %{
        name: desired_stream,
        external: %{api: hub_api}
      },
      storage: :file,
      retention: :limits,
      discard: :new,
      max_msgs_per_subject: 1,
      allow_direct: true,
      allow_rollup_hdrs: true,
      deny_delete: true,
      max_age: 0,
      max_bytes: max_bytes,
      num_replicas: replicas,
      duplicate_window: 120_000_000_000
    }
  end

  @doc """
  JetStream KV stream configuration for `KV_gnmi_block_leases` on an edge
  leaf's local `edge_<site_id>` JetStream domain so HA 128-block leases operate
  locally without WAN round-trips.
  """
  @spec gnmi_block_leases_stream_config(keyword()) :: map()
  def gnmi_block_leases_stream_config(opts \\ []) do
    lease_bucket = ManagedComponentNatsPermissions.gnmi_lease_bucket()
    lease_stream = "KV_" <> lease_bucket
    max_bytes = Keyword.get(opts, :max_bytes, 1_048_576)
    replicas = Keyword.get(opts, :replicas, 1)

    %{
      name: lease_stream,
      subjects: ["$KV.#{lease_bucket}.>"],
      description: "Local 128-block fenced leases for gNMI collector HA pools",
      storage: :file,
      retention: :limits,
      discard: :new,
      max_msgs_per_subject: 1,
      allow_direct: true,
      allow_rollup_hdrs: true,
      deny_delete: false,
      max_age: 0,
      max_bytes: max_bytes,
      num_replicas: replicas,
      duplicate_window: 120_000_000_000
    }
  end

  @doc """
  Provisions both `KV_serviceradar-gnmi-desired` (mirrored from `$JS.hub.API`)
  and `KV_gnmi_block_leases` (local) on the edge leaf's `edge_<site_id>`
  JetStream domain via JetStream API requests.
  """
  @spec provision_gnmi_leaf_streams(
          (String.t(), binary() -> {:ok, map()} | {:error, term()}),
          map() | String.t(),
          keyword()
        ) :: :ok | {:error, term()}
  def provision_gnmi_leaf_streams(request, edge_site_or_id, opts \\ [])
      when is_function(request, 2) do
    domain =
      case edge_site_or_id do
        %{id: id} when is_binary(id) and id != "" ->
          ManagedComponentNatsPermissions.jetstream_domain(id)

        %{edge_site_id: id} when is_binary(id) and id != "" ->
          ManagedComponentNatsPermissions.jetstream_domain(id)

        id when is_binary(id) and id != "" ->
          ManagedComponentNatsPermissions.jetstream_domain(id)

        _ ->
          raise ArgumentError, "edge_site_or_id must contain a non-empty site id"
      end

    api = "$JS.#{domain}.API"
    desired_cfg = gnmi_desired_mirror_config(opts)
    leases_cfg = gnmi_block_leases_stream_config(opts)

    with :ok <- ensure_leaf_stream(request, api, desired_cfg) do
      ensure_leaf_stream(request, api, leases_cfg)
    end
  end

  defp ensure_leaf_stream(request, api, config) do
    stream_name = config.name

    case request.("#{api}.STREAM.INFO.#{stream_name}", "") do
      {:ok, %{"config" => _}} ->
        :ok

      {:error, %{"code" => 404}} ->
        create_leaf_stream(request, api, stream_name, config)

      {:error, %{"err_code" => 10_059}} ->
        create_leaf_stream(request, api, stream_name, config)

      {:error, _} = err ->
        err

      _ ->
        create_leaf_stream(request, api, stream_name, config)
    end
  end

  defp create_leaf_stream(request, api, stream_name, config) do
    case request.("#{api}.STREAM.CREATE.#{stream_name}", Jason.encode!(config)) do
      {:ok, %{"error" => err}} -> {:error, err}
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp render_upstream_hybrid_kex(false), do: ""

  defp render_upstream_hybrid_kex(_) do
    """
                    min_version: "1.3"
                    curve_preferences: ["X25519MLKEM768"]
    """
  end

  defp render_credentials_line(true) do
    """
                # NATS account credentials minted for this leaf
                credentials: "/etc/nats/creds/account.creds"
    """
  end

  # The hub authenticates the leaf by its mTLS certificate; no creds file ships.
  defp render_credentials_line(_), do: ""

  defp render_mqtt_listener(nil, _local_tls), do: ""

  defp render_mqtt_listener(mqtt, local_tls) when is_map(mqtt) do
    case normalize_mqtt_config(mqtt, local_tls) do
      {:ok, nil} ->
        ""

      {:ok, %{"tls" => true} = normalized} ->
        tls_block = """
            tls {
                cert_file: #{nats_string(normalized["cert_file"])}
                key_file: #{nats_string(normalized["key_file"])}
                ca_file: #{nats_string(normalized["ca_file"])}
                verify: true
                verify_and_map: true
            }
        """

        """

        # Native MQTT 3.1.1 listener for site-local camera event push
        mqtt {
            port: #{normalized["port"]}
        #{tls_block}}
        """

      {:ok, normalized} ->
        """

        # Native MQTT 3.1.1 listener for site-local camera event push
        mqtt {
            port: #{normalized["port"]}
        }
        """

      {:error, message} ->
        raise ArgumentError, message
    end
  end

  defp render_mqtt_listener(_mqtt, _local_tls), do: ""

  defp normalize_mqtt_config(mqtt, local_tls) when is_map(mqtt) do
    if map_bool(mqtt, :enabled, false) do
      port = map_value(mqtt, :port) || 8883
      tls_enabled = map_bool(mqtt, :tls, true)
      allow_insecure = map_bool(mqtt, :allow_insecure_plaintext, false)

      cond do
        not (is_integer(port) and port >= 1 and port <= 65_535) ->
          {:error, "mqtt port must be an integer between 1 and 65535, got: #{inspect(port)}"}

        not tls_enabled and not allow_insecure ->
          {:error, "mqtt tls: false requires explicit allow_insecure_plaintext: true (lab-only)"}

        tls_enabled ->
          cert_file =
            map_value(mqtt, :cert_file) ||
              if(local_tls,
                do: local_tls <> "/component.pem",
                else: "/etc/nats/certs/nats-server.pem"
              )

          key_file =
            map_value(mqtt, :key_file) ||
              if(local_tls,
                do: local_tls <> "/component-key.pem",
                else: "/etc/nats/certs/nats-server-key.pem"
              )

          ca_file =
            map_value(mqtt, :ca_file) ||
              if(local_tls, do: local_tls <> "/root.pem", else: "/etc/nats/certs/ca-chain.pem")

          {:ok,
           %{
             "enabled" => true,
             "port" => port,
             "tls" => true,
             "cert_file" => cert_file,
             "key_file" => key_file,
             "ca_file" => ca_file
           }}

        true ->
          {:ok,
           %{
             "enabled" => true,
             "port" => port,
             "tls" => false,
             "allow_insecure_plaintext" => true
           }}
      end
    else
      {:ok, nil}
    end
  end

  defp map_bool(map, key, default) do
    case Map.fetch(map, key) do
      {:ok, value} when is_boolean(value) ->
        value

      _ ->
        case Map.fetch(map, Atom.to_string(key)) do
          {:ok, value} when is_boolean(value) -> value
          _ -> default
        end
    end
  end

  @doc false
  @spec render_direct_leaf_authorization(list()) :: String.t()
  def render_direct_leaf_authorization([]), do: ""

  def render_direct_leaf_authorization(identities) when is_list(identities) do
    users =
      identities
      |> Enum.map(&render_direct_leaf_user/1)
      |> Enum.reject(&is_nil/1)

    if users == [] do
      ""
    else
      String.trim("""
      # Assignment-scoped direct OTEL identities. This block is rendered from
      # server-owned identity records; no account seed or broad platform user
      # is installed on the leaf.
      authorization {
          # Preserve the existing local collector behavior when an ACL block
          # is introduced. Every direct identity below has explicit
          # permissions and therefore does not inherit these defaults.
          default_permissions: {
              publish: {
                  allow: ["logs.>", "logs.otel", "otel.traces.>",
                          "otel.metrics.>", "events.netflow.>",
                          "events.falco.>", "netflow.>", "flow.host-slice.>",
                          "flow.raw.>", "$JS.API.>", "$JS.ACK.>", "_INBOX.>"]
                  deny: ["$SYS.>"]
              }
              subscribe: {
                  allow: ["$JS.API.>", "$JS.ACK.>", "_INBOX.>"]
                  deny: ["$SYS.>"]
              }
          }
          users: [
      #{Enum.join(users, ",\n")}
          ]
      }
      """)
    end
  end

  def render_direct_leaf_authorization(_identities), do: ""

  defp render_direct_leaf_user(identity) do
    case normalize_direct_leaf_identity(identity) do
      %{
        "component_id" => component_id,
        "partition_id" => partition_id,
        "scope" => %{"publish" => publish, "subscribe" => subscribe}
      } ->
        cn = "CN=#{component_id}.#{partition_id}.serviceradar"

        String.trim("""
            {
                user: #{nats_string(cn)}
                permissions: {
                    publish: {
                        allow: #{nats_strings(publish)}
                        deny: ["$SYS.>", "_INBOX.>"]
                    }
                    subscribe: {
                        allow: #{nats_strings(subscribe)}
                        deny: ["$SYS.>"]
                    }
                }
            }
        """)

      nil ->
        nil
    end
  end

  defp normalize_direct_leaf_identity(identity) when is_map(identity) do
    with component_id when is_binary(component_id) <- map_value(identity, :component_id),
         partition_id when is_binary(partition_id) <- map_value(identity, :partition_id),
         scope when is_map(scope) <- map_value(identity, :scope),
         publish when is_list(publish) <- map_value(scope, :publish),
         subscribe when is_list(subscribe) <- map_value(scope, :subscribe) do
      %{
        "component_id" => component_id,
        "partition_id" => partition_id,
        "scope" => %{
          "publish" => Enum.map(publish, &to_string/1),
          "subscribe" => Enum.map(subscribe, &to_string/1)
        }
      }
    else
      _ -> nil
    end
  end

  defp normalize_direct_leaf_identity(_identity), do: nil

  defp nats_strings(values), do: values |> Enum.map_join(", ", &nats_string/1) |> then(&"[#{&1}]")
  defp nats_string(value), do: Jason.encode!(to_string(value))

  defp jetstream_domain(%{id: id}) when is_binary(id) and id != "",
    do: ManagedComponentNatsPermissions.jetstream_domain(id)

  defp jetstream_domain(_edge_site) do
    raise ArgumentError,
          "edge_site must include a non-empty :id to derive a unique JetStream domain"
  end

  defp map_value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  @doc """
  Generates the setup script for deploying the NATS leaf server.

  The script targets the `serviceradar-nats` package (Oracle Linux 9 / RHEL
  RPM, or the Debian package): it installs the config at
  `/etc/nats/nats-server.conf` (backing up the packaged file), the certificates
  under `/etc/nats/certs` and, when present, `creds/account.creds` under
  `/etc/nats/creds`, owned by the packaged `nats` user and `serviceradar` group.
  It validates the config with `nats-server -t` before enabling and restarting
  `serviceradar-nats.service`. It runs from any working directory.

  Deprecated for new edge deployments: the standalone `serviceradar-nats` OS
  package is retired from `RELEASE_PACKAGES`. Deploy new edge leaves as the
  `nats-leaf` native add-on (`serviceradar-addon-nats-leaf`) and follow
  `docs/nats-leaf-addon-migration-runbook.md` when migrating legacy hosts.

  Options:
    * `:with_credentials` - also install `creds/account.creds` (default: false)
  """
  @spec generate_setup_script(map(), keyword()) :: String.t()
  def generate_setup_script(edge_site, opts \\ []) do
    site_name = shell_single_quote(edge_site.name)
    with_credentials = Keyword.get(opts, :with_credentials, false)

    creds_block =
      if with_credentials do
        """
        install -d -m 0750 -o nats -g serviceradar /etc/nats/creds
        install -m 0600 -o nats -g serviceradar creds/account.creds /etc/nats/creds/account.creds
        """
      else
        ""
      end

    """
    #!/bin/bash
    # NATS Leaf Server Setup Script
    # Generated for EdgeSite: #{edge_site.name} (#{edge_site.slug})
    #
    # Requires the legacy serviceradar-nats package (provides /usr/bin/nats-server
    # and serviceradar-nats.service). Run as root from anywhere.
    #
    # DEPRECATED: serviceradar-nats is retired from RELEASE_PACKAGES. New edge
    # deployments use the nats-leaf native add-on (serviceradar-addon-nats-leaf).
    # See docs/nats-leaf-addon-migration-runbook.md for migrating legacy hosts.

    set -euo pipefail

    SITE_NAME='#{site_name}'
    UNIT=serviceradar-nats
    BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    cd "$BUNDLE_DIR"

    printf 'Setting up NATS leaf server for %s...\\n' "$SITE_NAME"

    if [ "$(id -u)" -ne 0 ]; then
        echo "Please run as root or with sudo" >&2
        exit 1
    fi

    if [ ! -x /usr/bin/nats-server ] || ! systemctl cat "$UNIT.service" >/dev/null 2>&1; then
        echo "ERROR: the serviceradar-nats package is not installed." >&2
        echo "Install it first, e.g. on Oracle Linux 9 / RHEL:" >&2
        echo "  sudo dnf install ./serviceradar-nats-<version>.x86_64.rpm" >&2
        exit 1
    fi

    if ! id -u nats >/dev/null 2>&1 || ! getent group serviceradar >/dev/null; then
        echo "ERROR: the nats user or serviceradar group is missing (reinstall serviceradar-nats)." >&2
        exit 1
    fi

    echo "Installing certificates..."
    install -d -m 0750 -o nats -g serviceradar /etc/nats /etc/nats/certs
    install -m 0644 -o nats -g serviceradar nats/certs/nats-server.pem /etc/nats/certs/nats-server.pem
    install -m 0600 -o nats -g serviceradar nats/certs/nats-server-key.pem /etc/nats/certs/nats-server-key.pem
    install -m 0644 -o nats -g serviceradar nats/certs/nats-leaf.pem /etc/nats/certs/nats-leaf.pem
    install -m 0600 -o nats -g serviceradar nats/certs/nats-leaf-key.pem /etc/nats/certs/nats-leaf-key.pem
    install -m 0644 -o nats -g serviceradar nats/certs/ca-chain.pem /etc/nats/certs/ca-chain.pem
    #{creds_block}
    install -d -m 0750 -o nats -g serviceradar /var/lib/nats /var/lib/nats/jetstream /var/log/nats
    # systemd opens append logs as root before dropping to the service user.
    # Pre-create them, and repair files left by an earlier failed start.
    touch /var/log/nats/nats.log /var/log/nats/nats-error.log
    chown nats:serviceradar /var/log/nats/nats.log /var/log/nats/nats-error.log
    chmod 0640 /var/log/nats/nats.log /var/log/nats/nats-error.log

    echo "Validating configuration..."
    nats-server -c nats/nats-leaf.conf -t

    echo "Installing configuration..."
    if [ -f /etc/nats/nats-server.conf ] && ! cmp -s nats/nats-leaf.conf /etc/nats/nats-server.conf; then
        cp -p /etc/nats/nats-server.conf "/etc/nats/nats-server.conf.bak.$(date +%Y%m%d%H%M%S)"
    fi
    install -m 0640 -o nats -g serviceradar nats/nats-leaf.conf /etc/nats/nats-server.conf

    # SELinux (Oracle Linux 9): give the installed files their default labels.
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -R /etc/nats /var/lib/nats /var/log/nats || true
    fi

    echo "Enabling and restarting $UNIT..."
    systemctl daemon-reload
    systemctl enable "$UNIT"
    systemctl restart "$UNIT"

    sleep 2
    if systemctl is-active --quiet "$UNIT"; then
        echo ""
        echo "NATS leaf server is running."
        echo "Check status: systemctl status $UNIT"
        echo "View logs:    journalctl -u $UNIT -f   (and /var/log/nats/nats.log)"
    else
        echo "" >&2
        echo "ERROR: $UNIT failed to start" >&2
        echo "Check logs: journalctl -u $UNIT -n 50; tail -n 50 /var/log/nats/nats.log" >&2
        exit 1
    fi
    """
  end

  @doc """
  TLS URL collectors on this host use to reach the leaf.

  A wildcard bind (`0.0.0.0`, `::`, `*`) is not a client address. Collectors
  installed beside the leaf dial loopback. An operator who places collectors
  on another machine sets `nats_leaf_url` instead.
  """
  @spec client_url(String.t() | nil) :: String.t()
  def client_url(listen) when is_binary(listen) do
    trimmed = String.trim(listen)

    cond do
      trimmed == "" ->
        "tls://127.0.0.1:4222"

      String.starts_with?(trimmed, "tls://") ->
        trimmed

      true ->
        {host, port} = split_listen(trimmed)
        "tls://#{format_client_host(loopback_host(host))}:#{port}"
    end
  end

  def client_url(_listen), do: "tls://127.0.0.1:4222"

  defp split_listen(listen) do
    case Regex.run(~r/^\[([^\]]+)\]:(\d+)$/, listen) do
      [_, host, port] ->
        {host, port}

      _ ->
        case Regex.run(~r/^([^:]+):(\d+)$/, listen) do
          [_, host, port] -> {host, port}
          _ -> {"127.0.0.1", "4222"}
        end
    end
  end

  defp loopback_host(host) when host in ["0.0.0.0", "*", ""], do: "127.0.0.1"
  defp loopback_host("::"), do: "::1"
  defp loopback_host(host), do: host

  defp format_client_host(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  @doc """
  Generates the README for the legacy edge site bundle.

  Deprecated for new edge deployments: the standalone `serviceradar-nats` OS
  package is retired from `RELEASE_PACKAGES`. Use the `nats-leaf` native add-on
  (`serviceradar-addon-nats-leaf`) and see
  `docs/nats-leaf-addon-migration-runbook.md` to migrate existing hosts.
  """
  @spec generate_readme(map(), keyword()) :: String.t()
  def generate_readme(edge_site, opts \\ []) do
    creds_line =
      if Keyword.get(opts, :with_credentials, false) do
        "- `creds/account.creds` - NATS user credentials minted for this leaf\n"
      else
        ""
      end

    """
    # NATS Leaf Server Bundle (Legacy)

    > **Deprecated:** The standalone `serviceradar-nats` OS package is retired
    > from release artifacts (`RELEASE_PACKAGES = ["agent", "cli"]`). New edge
    > deployments should run the `nats-leaf` native add-on
    > (`serviceradar-addon-nats-leaf`) managed by `serviceradar-agent`. To
    > migrate an existing `serviceradar-nats.service` host, follow
    > `docs/nats-leaf-addon-migration-runbook.md`.

    **Site:** #{edge_site.name}
    **Generated:** #{DateTime.to_iso8601(DateTime.utc_now())}

    ## Contents

    - `nats/nats-leaf.conf` - NATS server configuration
    - `nats/certs/` - TLS certificates
      - `nats-server.pem` / `nats-server-key.pem` - server certificate for local clients
      - `nats-leaf.pem` / `nats-leaf-key.pem` - leaf certificate for the upstream connection
      - `ca-chain.pem` - CA certificate chain
    #{creds_line}- `setup.sh` - automated setup script
    - `README.md` - this file

    The leaf authenticates to the ServiceRadar hub with `nats-leaf.pem` (mTLS).

    ## Quick Start (Oracle Linux 9)

    1. Install the serviceradar-nats package:

       ```bash
       sudo dnf install ./serviceradar-nats-<version>.x86_64.rpm
       ```

    2. Run the setup script:

       ```bash
       sudo bash ./setup.sh
       ```

    3. Verify the connection:

       ```bash
       systemctl status serviceradar-nats
       journalctl -u serviceradar-nats -f
       ```

    ## Manual Installation

    1. Copy `nats/certs/*` to `/etc/nats/certs/` (owner `nats:serviceradar`, keys mode 0600)
    2. Copy `nats/nats-leaf.conf` to `/etc/nats/nats-server.conf`
    3. Validate: `nats-server -c /etc/nats/nats-server.conf -t`
    4. Restart: `systemctl restart serviceradar-nats`

    ## Connecting Collectors

    Collectors deployed at this site should connect to:

    ```
    #{collector_client_url(edge_site, opts)}
    ```

    The local listener requires TLS with a client certificate from the
    ServiceRadar CA.

    ## Troubleshooting

    - Status: `systemctl status serviceradar-nats`
    - Logs: `journalctl -u serviceradar-nats -f` and `/var/log/nats/nats.log`
    - Config check: `nats-server -c /etc/nats/nats-server.conf -t`
    - Look for "Leafnode connection created" in the log to confirm the upstream link.

    ## Certificate Expiration

    Certificates in this bundle are valid for 1 year. To renew, regenerate the
    configuration in the ServiceRadar admin console, download a new bundle and
    run `setup.sh` again.
    """
  end

  defp collector_client_url(edge_site, opts) do
    case Map.get(edge_site, :nats_leaf_url) do
      url when is_binary(url) and url != "" -> url
      _ -> client_url(Keyword.get(opts, :local_listen))
    end
  end

  defp shell_single_quote(value) do
    value
    |> to_string()
    |> String.replace("'", "'\"'\"'")
  end
end
