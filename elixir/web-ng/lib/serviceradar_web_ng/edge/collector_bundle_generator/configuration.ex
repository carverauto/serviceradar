defmodule ServiceRadarWebNG.Edge.CollectorBundleGenerator.Configuration do
  @moduledoc false

  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.Gnmi.CollectorBundle
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.LogCollectorLauncher
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.NatsConnection

  def service_name(type) when type in [:flowgger, :otel], do: "serviceradar-log-collector"
  def service_name(type) when type in [:netflow, :sflow], do: "serviceradar-flow-collector"
  def service_name(:trapd), do: "serviceradar-trapd"

  def filename(package) do
    case package.collector_type do
      :flowgger -> "flowgger.toml"
      :otel -> "otel.toml"
      :trapd -> "trapd.json"
      type when type in [:netflow, :sflow] -> "flow-collector.json"
      :falcosidekick -> "falcosidekick.yaml"
      :gnmi -> "gnmi-collector.env"
      _ -> "config.toml"
    end
  end

  @doc "Public configuration only for managed collectors; private keys remain on the enrolled host."
  def managed_configuration(package, component, local_leaf_binding) do
    root = "/etc/serviceradar/managed-components/#{component.component_id}"

    tls = %{
      cert_file: "#{root}/current/client/component.pem",
      key_file: "#{root}/current/client/component-key.pem",
      ca_file: "#{root}/current/client/root.pem"
    }

    policy = "/etc/serviceradar/managed-components/policy.json"
    local_file = if local_leaf_binding, do: "#{root}/local-leaf.json"

    domain =
      if Map.get(component, :edge_site_id),
        do: ManagedComponentNatsPermissions.jetstream_domain(component.edge_site_id)

    opts = [
      managed_tls: tls,
      policy_file: policy,
      local_leaf_file: local_file,
      partition: component.partition_id,
      jetstream_domain: domain
    ]

    nats_url = NatsConnection.get_nats_url(package)

    case component.component_type do
      "log-collector" ->
        %{
          "log-collector.toml" => LogCollectorLauncher.render(package.collector_type, nats_url, opts),
          "flowgger.toml" => generate_flowgger_config(package, opts),
          "otel.toml" => generate_otel_config(package, opts)
        }

      "flow-collector" ->
        %{"flow-collector.json" => generate_flow_config(package, opts)}

      "trapd" ->
        config = package |> generate_trapd_config(opts) |> Jason.decode!() |> Map.delete("nats_creds_file")

        security =
          tls
          |> Map.put(:mode, "mtls")
          |> Map.put(:cert_policy_file, policy)
          |> optional(:cert_policy_local_leaf_file, local_file)

        config =
          config
          |> Map.delete("nats_domain")
          |> optional("nats_domain", domain)
          |> Map.put("nats_security", security)
          |> Map.put("partition", component.partition_id)
          |> Map.put("grpc_security", tls |> Map.put(:mode, "mtls") |> Map.put(:cert_policy_file, policy))

        %{"trapd.json" => Jason.encode!(config, pretty: true)}

      "bmp-collector" ->
        config =
          optional(
            %{
              nats_url: nats_url,
              nats_tls_required: true,
              nats_tls_first: false,
              nats_tls_ca_cert_path: tls.ca_file,
              nats_tls_client_cert_path: tls.cert_file,
              nats_tls_client_key_path: tls.key_file,
              nats_cert_policy_file: policy
            },
            :nats_cert_policy_local_leaf_file,
            local_file
          )

        %{"bmp-collector.json" => Jason.encode!(optional(config, :nats_domain, domain), pretty: true)}

      "gnmi-collector" ->
        {:ok, base_config} =
          CollectorBundle.build_config(
            component_id: component.component_id,
            partition_id: component.partition_id,
            edge_site_id: Map.get(component, :edge_site_id),
            nats_url: nats_url,
            pool_id: get_in(package.config_overrides || %{}, ["pool_id"]) || "pool-core-01",
            ha_replicas: get_in(package.config_overrides || %{}, ["ha_replicas"]) || 1,
            dialout_listen_addr: get_in(package.config_overrides || %{}, ["dialout_listen_addr"])
          )

        config =
          base_config
          |> Map.merge(%{
            "nats_tls_required" => true,
            "nats_tls_ca_cert_path" => tls.ca_file,
            "nats_tls_client_cert_path" => tls.cert_file,
            "nats_tls_client_key_path" => tls.key_file,
            "nats_cert_policy_file" => policy
          })
          |> optional("nats_cert_policy_local_leaf_file", local_file)
          |> optional("nats_domain", domain)

        %{
          "gnmi-collector.env" => render_gnmi_env(config),
          "gnmi-collector.json" => Jason.encode!(config, pretty: true)
        }
    end
  end

  defp optional(map, _key, nil), do: map
  defp optional(map, key, value), do: Map.put(map, key, value)

  defp managed_flowgger_security(opts) do
    if opts[:managed_tls] do
      managed_output_lines(opts, :flowgger) <>
        ~s(\n\n[grpc]\nlisten_addr = "127.0.0.1:50044"\nmode = "mtls"\n) <> managed_server_tls(opts)
    end
  end

  defp managed_otel_security(opts) do
    if opts[:managed_tls], do: managed_output_lines(opts, :otel) <> "\n\n[grpc_tls]\n" <> managed_server_tls(opts)
  end

  defp managed_server_tls(opts) do
    Enum.map_join(Map.to_list(opts[:managed_tls]) ++ [{:cert_policy_file, opts[:policy_file]}], "\n", fn {key, value} ->
      "#{key} = #{encode_toml_value(value)}"
    end)
  end

  defp managed_output_lines(opts, kind) do
    case opts[:managed_tls] do
      nil ->
        nil

      tls ->
        fields =
          case kind do
            :flowgger ->
              [
                {"nats_domain", opts[:jetstream_domain]},
                {"nats_tls_ca_file", tls.ca_file},
                {"nats_tls_cert", tls.cert_file},
                {"nats_tls_key", tls.key_file},
                {"nats_cert_policy_file", opts[:policy_file]},
                {"nats_cert_policy_local_leaf_file", opts[:local_leaf_file]}
              ]

            :otel ->
              [
                {"cert_file", tls.cert_file},
                {"key_file", tls.key_file},
                {"ca_file", tls.ca_file},
                {"cert_policy_file", opts[:policy_file]},
                {"cert_policy_local_leaf_file", opts[:local_leaf_file]}
              ]
          end

        fields
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Enum.map_join("\n", fn {key, value} -> "#{key} = #{encode_toml_value(value)}" end)
    end
  end

  def filenames(%{collector_type: type} = package) when type in [:flowgger, :otel] do
    [filename(package), "log-collector.toml"]
  end

  def filenames(package), do: [filename(package)]

  def download_files(package, opts) do
    opts = Keyword.put(opts, :jetstream_domain, jetstream_domain(package))

    Enum.map(filenames(package), fn
      "log-collector.toml" = name ->
        url = NatsConnection.get_nats_url(package, opts)
        {name, LogCollectorLauncher.render(package.collector_type, url, opts)}

      name ->
        {name, render(package, opts)}
    end)
  end

  def render(package, opts) do
    case package.collector_type do
      :flowgger -> generate_flowgger_config(package, opts)
      :otel -> generate_otel_config(package, opts)
      :trapd -> generate_trapd_config(package, opts)
      type when type in [:netflow, :sflow] -> generate_flow_config(package, opts)
      :falcosidekick -> generate_falcosidekick_config(package, opts)
      :gnmi -> generate_gnmi_config(package, opts)
      _ -> generate_flowgger_config(package, opts)
    end
  end

  defp generate_gnmi_config(package, opts) do
    overrides = package.config_overrides || %{}

    edge_site_id =
      cond do
        is_binary(Map.get(package, :edge_site_id)) and Map.get(package, :edge_site_id) != "" ->
          package.edge_site_id

        match?(%{id: id} when is_binary(id) and id != "", Map.get(package, :edge_site)) ->
          package.edge_site.id

        true ->
          nil
      end

    nats_url = NatsConnection.get_nats_url(package, opts)
    partition = Keyword.get(opts, :partition, package.site || "default")

    {:ok, base_config} =
      CollectorBundle.build_config(
        pool_id: overrides["pool_id"] || "pool-core-01",
        partition_id: partition,
        edge_site_id: edge_site_id,
        nats_url: nats_url,
        ha_replicas: overrides["ha_replicas"] || 1,
        dialout_listen_addr: overrides["dialout_listen_addr"]
      )

    config =
      base_config
      |> Map.merge(%{
        "nats_tls_ca_cert_path" => "/etc/serviceradar/certs/ca-chain.pem",
        "nats_tls_client_cert_path" => "/etc/serviceradar/certs/collector.pem",
        "nats_tls_client_key_path" => "/etc/serviceradar/certs/collector-key.pem",
        "nats_creds_file" => "/etc/serviceradar/creds/nats.creds"
      })
      |> optional("nats_domain", opts[:jetstream_domain])

    render_gnmi_env(config)
  end

  defp render_gnmi_env(config) do
    lines = [
      "# ServiceRadar gNMI Collector Configuration",
      "SERVICERADAR_GNMI_COMPONENT_ID=#{config["component_id"]}",
      "SERVICERADAR_GNMI_POOL_ID=#{config["pool_id"]}",
      "SERVICERADAR_GNMI_PARTITION_ID=#{config["partition_id"]}",
      "SERVICERADAR_GNMI_DEPLOYMENT_MODE=#{config["deployment_mode"]}",
      "SERVICERADAR_GNMI_HA_REPLICAS=#{config["ha_replicas"]}",
      "SERVICERADAR_NATS_URL=#{config["nats_url"]}",
      config["nats_domain"] && "SERVICERADAR_NATS_DOMAIN=#{config["nats_domain"]}",
      config["jetstream_domain"] && "SERVICERADAR_JETSTREAM_DOMAIN=#{config["jetstream_domain"]}",
      "SERVICERADAR_GNMI_DESIRED_BUCKET=#{config["desired_bucket"]}",
      "SERVICERADAR_GNMI_LEASE_BUCKET=#{config["lease_bucket"]}",
      "SERVICERADAR_GNMI_REDEEM_SUBJECT=#{config["redeem_subject"]}",
      "SERVICERADAR_GNMI_PROBE_SUBJECT=#{config["probe_subject"]}",
      "SERVICERADAR_GNMI_METRICS_SUBJECT_PREFIX=#{config["metrics_subject_prefix"]}",
      "SERVICERADAR_GNMI_EVENTS_SUBJECT=#{config["events_subject"]}",
      config["dialout_listen_addr"] &&
        "SERVICERADAR_GNMI_DIALOUT_LISTEN_ADDR=#{config["dialout_listen_addr"]}",
      config["nats_tls_ca_cert_path"] &&
        "SERVICERADAR_NATS_CA_FILE=#{config["nats_tls_ca_cert_path"]}",
      config["nats_tls_client_cert_path"] &&
        "SERVICERADAR_NATS_CERT_FILE=#{config["nats_tls_client_cert_path"]}",
      config["nats_tls_client_key_path"] &&
        "SERVICERADAR_NATS_KEY_FILE=#{config["nats_tls_client_key_path"]}",
      config["nats_creds_file"] && "SERVICERADAR_NATS_CREDS_FILE=#{config["nats_creds_file"]}",
      config["nats_cert_policy_file"] &&
        "SERVICERADAR_NATS_CERT_POLICY_FILE=#{config["nats_cert_policy_file"]}",
      config["nats_cert_policy_local_leaf_file"] &&
        "SERVICERADAR_NATS_CERT_POLICY_LOCAL_LEAF_FILE=#{config["nats_cert_policy_local_leaf_file"]}"
    ]

    lines
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp generate_flowgger_config(package, opts) do
    nats_url = NatsConnection.get_nats_url(package, opts)
    site = Keyword.get(opts, :partition, package.site || "default")

    # Apply any config overrides
    input_listen = get_in(package.config_overrides, ["input", "listen"]) || "0.0.0.0:514"
    input_format = get_in(package.config_overrides, ["input", "format"]) || "auto"

    input_timezone =
      get_in(package.config_overrides, ["input", "rfc3164_timezone"]) ||
        get_in(package.config_overrides, ["input", "timezone"]) ||
        "UTC"

    """
    # ServiceRadar Flowgger Configuration
    # Package ID: #{package.id}
    # Site: #{site}
    # Generated: #{DateTime.to_iso8601(DateTime.utc_now())}

    [input]
    type = "udp"
    listen = #{encode_toml_value(input_listen)}
    format = #{encode_toml_value(input_format)}
    rfc3164_timezone = #{encode_toml_value(input_timezone)}

    [output]
    type = "nats"
    framing = "noop"
    partition = #{encode_toml_value(site)}
    nats_url = #{encode_toml_value(nats_url)}
    nats_subject = "logs.normalized.syslog"
    nats_stream = "events"
    #{managed_flowgger_security(opts) || download_flowgger_security(opts)}
    """
  end

  defp generate_otel_config(package, opts) do
    nats_url = NatsConnection.get_nats_url(package, opts)
    site = Keyword.get(opts, :partition, package.site || "default")

    # Apply any config overrides
    grpc_port = normalize_port(get_in(package.config_overrides, ["server", "port"]), 4317)
    domain = opts[:jetstream_domain]

    """
    # ServiceRadar OpenTelemetry Collector Configuration
    # Package ID: #{package.id}
    # Site: #{site}
    # Generated: #{DateTime.to_iso8601(DateTime.utc_now())}

    [server]
    bind_address = "0.0.0.0"
    port = #{encode_toml_value(grpc_port)}

    [nats]
    url = #{encode_toml_value(nats_url)}
    subject = "otel"
    logs_subject = "logs.otel"
    stream = "events"
    timeout_secs = 30
    #{if domain, do: "domain = #{encode_toml_value(domain)}"}
    #{if opts[:managed_tls], do: "", else: "creds_file = #{encode_toml_value(NatsConnection.credentials_path())}"}

    [nats.tls]
    #{managed_otel_security(opts) || download_otel_security()}
    """
  end

  defp download_flowgger_security(opts) do
    """
    #{if domain = opts[:jetstream_domain], do: "nats_domain = #{encode_toml_value(domain)}"}
    nats_tls_ca_file = "/etc/serviceradar/certs/ca-chain.pem"
    nats_tls_cert = "/etc/serviceradar/certs/collector.pem"
    nats_tls_key = "/etc/serviceradar/certs/collector-key.pem"
    nats_creds_file = #{encode_toml_value(NatsConnection.credentials_path())}

    [grpc]
    listen_addr = "127.0.0.1:50044"
    mode = "mtls"
    cert_dir = "/etc/serviceradar/certs"
    cert_file = "/etc/serviceradar/certs/collector.pem"
    key_file = "/etc/serviceradar/certs/collector-key.pem"
    ca_file = "/etc/serviceradar/certs/ca-chain.pem"
    """
  end

  defp download_otel_security do
    """
    cert_file = "/etc/serviceradar/certs/collector.pem"
    key_file = "/etc/serviceradar/certs/collector-key.pem"
    ca_file = "/etc/serviceradar/certs/ca-chain.pem"

    [grpc_tls]
    cert_file = "/etc/serviceradar/certs/collector.pem"
    key_file = "/etc/serviceradar/certs/collector-key.pem"
    ca_file = "/etc/serviceradar/certs/ca-chain.pem"
    """
  end

  defp generate_trapd_config(package, opts) do
    nats_url = NatsConnection.get_nats_url(package, opts)
    site = Keyword.get(opts, :partition, package.site || "default")

    # Apply any config overrides
    listen_addr = get_in(package.config_overrides, ["listen_addr"]) || "0.0.0.0:162"
    grpc_port = get_in(package.config_overrides, ["grpc_port"]) || 50_043
    domain = jetstream_domain(package)

    config =
      optional(
        %{
          "listen_addr" => listen_addr,
          "nats_url" => nats_url,
          "partition" => site,
          "nats_creds_file" => NatsConnection.credentials_path(),
          "nats_security" => %{
            "mode" => "mtls",
            "cert_file" => "/etc/serviceradar/certs/collector.pem",
            "key_file" => "/etc/serviceradar/certs/collector-key.pem",
            "ca_file" => "/etc/serviceradar/certs/ca-chain.pem"
          },
          "grpc_listen_addr" => "0.0.0.0:#{grpc_port}",
          "grpc_security" => %{
            "mode" => "mtls",
            "cert_dir" => "/etc/serviceradar/certs",
            "cert_file" => "/etc/serviceradar/certs/collector.pem",
            "key_file" => "/etc/serviceradar/certs/collector-key.pem",
            "ca_file" => "/etc/serviceradar/certs/ca-chain.pem"
          }
        },
        "nats_domain",
        domain
      )

    Jason.encode!(config, pretty: true)
  end

  defp jetstream_domain(package) do
    cond do
      is_binary(Map.get(package, :edge_site_id)) and Map.get(package, :edge_site_id) != "" ->
        ManagedComponentNatsPermissions.jetstream_domain(package.edge_site_id)

      match?(%{id: id} when is_binary(id) and id != "", Map.get(package, :edge_site)) ->
        ManagedComponentNatsPermissions.jetstream_domain(package.edge_site.id)

      true ->
        nil
    end
  end

  defp generate_flow_config(package, opts) do
    {protocol, default_addr} =
      if package.collector_type == :sflow, do: {"sflow", "0.0.0.0:6343"}, else: {"netflow", "0.0.0.0:2055"}

    address = get_in(package.config_overrides, ["listen_addr"]) || default_addr
    {security, creds} = flow_security(opts)

    %{
      nats_url: NatsConnection.get_nats_url(package, opts),
      stream_name: "flows",
      partition: Keyword.get(opts, :partition, package.site || "default"),
      security: security,
      listeners: [%{protocol: protocol, listen_addr: address, subject: "flows.raw.#{protocol}"}]
    }
    |> optional(:nats_domain, opts[:jetstream_domain])
    |> optional(:nats_creds_file, creds)
    |> Jason.encode!(pretty: true)
  end

  defp flow_security(opts) do
    case opts[:managed_tls] do
      nil ->
        tls = %{
          cert_file: "/etc/serviceradar/certs/collector.pem",
          key_file: "/etc/serviceradar/certs/collector-key.pem",
          ca_file: "/etc/serviceradar/certs/ca-chain.pem"
        }

        {%{mode: "mtls", tls: tls}, NatsConnection.credentials_path()}

      tls ->
        security = %{mode: "mtls", tls: tls, cert_policy_file: opts[:policy_file]}
        {optional(security, :cert_policy_local_leaf_file, opts[:local_leaf_file]), nil}
    end
  end

  defp generate_falcosidekick_config(package, opts) do
    nats_url = NatsConnection.get_nats_url(package, opts)

    # Apply any config overrides
    namespace =
      get_in(package.config_overrides, ["namespace"]) || "demo"

    release_name =
      get_in(package.config_overrides, ["release_name"]) || "falcosidekick-nats-auth"

    subject_template =
      get_in(package.config_overrides, ["subject_template"]) || "falco.<priority>.<rule>"

    agent_id_template =
      get_in(package.config_overrides, ["agent_id_template"]) ||
        ~s({{ with index . "k8s.node.name" }}agent-{{ . }}{{ end }})

    otlp_endpoint =
      get_in(package.config_overrides, ["otlp_endpoint"]) ||
        "https://serviceradar-log-collector:4317"

    """
    # Falcosidekick Helm Values for ServiceRadar
    # Package ID: #{package.id}
    # Site: #{package.site || "default"}
    # Generated: #{DateTime.to_iso8601(DateTime.utc_now())}
    #
    # Usage:
    #   helm upgrade -n #{namespace} #{release_name} falcosecurity/falcosidekick \\
    #     -f falcosidekick.yaml
    #
    # Or run the included deploy.sh script which verifies the shared runtime
    # cert secret and runs helm upgrade for you.

    config:
      nats:
        hostport: "#{nats_url}"
        mutualtls: true
        checkcert: true
        subjecttemplate: "#{subject_template}"
        minimumpriority: "debug"
      templatedfields:
        serviceradar.agent_id: '#{agent_id_template}'
      tlsclient:
        cacertfile: /etc/serviceradar/certs/root.pem
      mutualtlsclient:
        cacertfile: /etc/serviceradar/certs/root.pem
        certfile: /etc/serviceradar/certs/falcosidekick.pem
        keyfile: /etc/serviceradar/certs/falcosidekick-key.pem
      otlp:
        metrics:
          endpoint: "#{otlp_endpoint}"
          protocol: grpc
          checkcert: true
          minimumpriority: "debug"
          extraenvvars:
            OTEL_EXPORTER_OTLP_METRICS_CERTIFICATE: /etc/serviceradar/certs/root.pem
            OTEL_EXPORTER_OTLP_METRICS_CLIENT_CERTIFICATE: /etc/serviceradar/certs/falcosidekick.pem
            OTEL_EXPORTER_OTLP_METRICS_CLIENT_KEY: /etc/serviceradar/certs/falcosidekick-key.pem

    extraVolumes:
      - name: serviceradar-certs
        secret:
          secretName: serviceradar-runtime-certs
          items:
            - key: root.pem
              path: root.pem
            - key: falcosidekick.pem
              path: falcosidekick.pem
            - key: falcosidekick-key.pem
              path: falcosidekick-key.pem

    extraVolumeMounts:
      - name: serviceradar-certs
        mountPath: /etc/serviceradar/certs
        readOnly: true
    """
  end

  defp encode_toml_value(value) do
    # Jason encoding works well for TOML strings/numbers/booleans
    Jason.encode!(value)
  end

  defp normalize_port(nil, default), do: default

  defp normalize_port(value, default) when is_integer(value) do
    if value > 0 and value <= 65_535, do: value, else: default
  end

  defp normalize_port(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {port, ""} -> normalize_port(port, default)
      _ -> default
    end
  end

  defp normalize_port(_, default), do: default
end
