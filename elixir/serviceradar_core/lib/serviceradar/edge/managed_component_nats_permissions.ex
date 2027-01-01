defmodule ServiceRadar.Edge.ManagedComponentNatsPermissions do
  @moduledoc "Canonical subject grants for the fixed managed-service configuration."

  alias ServiceRadar.NATS.MqttClientPermissions

  @hub_jetstream_domain "hub"
  @zen_rule_bucket "serviceradar-zen-rules"
  @gnmi_desired_bucket "serviceradar-gnmi-desired"
  @gnmi_lease_bucket "gnmi_block_leases"

  @raw_telemetry_subjects [
    "logs.>",
    "otel.>",
    "flows.raw.>",
    "traps.snmp.>",
    "arancini.>",
    "events.>",
    "metrics.>"
  ]

  @doc "Raw telemetry subjects blocked from core-NATS leaf forwarding (One-Path rule)."
  @spec raw_telemetry_subjects() :: [String.t()]
  def raw_telemetry_subjects, do: @raw_telemetry_subjects

  @doc """
  Subject grants for one managed component, or nil when it gets none.

  A `nats-leaf` without an edge site has no JetStream domain to scope its API
  grant to, so it gets no grant at all rather than a wildcard over every edge
  domain.
  """
  def for_component(%{component_type: "nats-leaf"} = component) do
    case edge_site_id(component) do
      nil ->
        nil

      id ->
        js_api = "$JS.#{jetstream_domain(id)}.API.>"

        allow =
          [
            js_api,
            "$JS.S.>",
            "$JS.M.>",
            "$JSC.R.>",
            "$JS.FC.>",
            "$JS.ACK.>",
            "_INBOX.>",
            "serviceradar.control.>"
          ] ++
            rule_bucket_api_subjects("$JS.#{@hub_jetstream_domain}.API") ++
            gnmi_desired_bucket_api_subjects("$JS.#{@hub_jetstream_domain}.API")

        %{
          publish: allow,
          subscribe: allow,
          publish_deny: @raw_telemetry_subjects,
          subscribe_deny: @raw_telemetry_subjects
        }
    end
  end

  def for_component(%{component_type: "mqtt-camera"} = component) do
    metadata = Map.get(component, :metadata) || %{}

    case MqttClientPermissions.callout_permissions(metadata["vendor"], metadata["site"]) do
      {:ok, permissions} -> permissions
      {:error, _reason} -> nil
    end
  end

  def for_component(%{component_type: "trapd", partition_id: partition})
      when is_binary(partition) and partition != "" do
    %{publish: trap_subjects(partition), subscribe: ["_INBOX.>"]}
  end

  def for_component(%{component_type: "gnmi-collector"} = component) do
    gnmi_collector_permissions(component)
  end

  def for_component(%{component_type: type, nats_permissions: permissions})
      when is_map(permissions) do
    if ServiceRadar.Edge.ManagedComponent.infrastructure_type?(type) do
      for key <- [:publish, :subscribe, :publish_deny, :subscribe_deny],
          value = Map.get(permissions, key, Map.get(permissions, Atom.to_string(key))),
          is_list(value),
          into: %{},
          do: {key, value}
    end
  end

  def for_component(component) do
    case transport(component.component_type) do
      nil ->
        nil

      %{subjects: subjects, stream: stream} ->
        requests = stream_requests(component, stream)

        rules_grants =
          if component.component_type == "log-collector", do: rule_requests(component), else: []

        %{
          publish: subjects ++ requests ++ rules_grants ++ ["$JS.ACK.>", "_INBOX.>"],
          subscribe: ["_INBOX.>"]
        }
    end
  end

  # Downloaded packages enable a single input. Keep their publish scope to
  # that input while sharing stream-management subjects with managed hosts.
  @doc "NATS grants for one downloadable collector package."
  def for_package(%{collector_type: :log_collector} = package) do
    grants(
      ["logs.normalized.syslog", "logs.otel", "otel.traces.>", "otel.metrics.>"] ++
        stream_requests(package, "events") ++ rule_requests(package)
    )
  end

  def for_package(%{collector_type: :flowgger} = package) do
    grants(
      ["logs.normalized.syslog"] ++ stream_requests(package, "events") ++ rule_requests(package)
    )
  end

  def for_package(%{collector_type: :otel} = package) do
    grants(["otel.traces.>", "otel.metrics.>", "logs.otel"] ++ stream_requests(package, "events"))
  end

  def for_package(%{collector_type: :flow_collector} = package) do
    grants(["flows.raw.netflow", "flows.raw.sflow"] ++ stream_requests(package, "flows"))
  end

  def for_package(%{collector_type: type} = package) when type in [:netflow, :sflow] do
    grants(["flows.raw.#{type}"] ++ stream_requests(package, "flows"))
  end

  def for_package(%{collector_type: :trapd, site: site}),
    do: grants(trap_subjects(site || "default"))

  def for_package(%{collector_type: :bmp} = package) do
    grants(
      ["arancini.updates.>", "arancini.peers.>", "arancini.routers.>"] ++
        stream_requests(package, "ARANCINI_CAUSAL")
    )
  end

  def for_package(%{collector_type: :k8s_inventory} = package) do
    grants(
      ["inventory.k8s.public_endpoints", "inventory.k8s.nodes"] ++
        stream_requests(package, "k8s_inventory")
    )
  end

  def for_package(%{collector_type: :trivy_sidecar} = package) do
    grants(["trivy.report.>"] ++ stream_requests(package, "trivy_reports"))
  end

  def for_package(%{collector_type: :falcosidekick}),
    do: %{publish_allow: ["events.falco.>"], subscribe_allow: []}

  def for_package(%{collector_type: :gnmi} = package) do
    %{publish: publish_allow, subscribe: subscribe_allow} = gnmi_collector_permissions(package)

    %{
      publish_allow: publish_allow,
      publish_deny: ["$KV.#{@gnmi_desired_bucket}.>"],
      subscribe_allow: subscribe_allow,
      allow_responses: true,
      max_responses: 16
    }
  end

  defp grants(subjects), do: %{publish_allow: subjects, subscribe_allow: ["_INBOX.>"]}

  defp jetstream_api_prefix(component) do
    case edge_site_id(component) do
      nil -> "$JS.API"
      id -> "$JS.#{jetstream_domain(id)}.API"
    end
  end

  defp stream_requests(api, stream) when is_binary(api) do
    requests = for action <- ["INFO", "CREATE", "UPDATE"], do: "#{api}.STREAM.#{action}.#{stream}"

    if stream == "flows", do: ["#{api}.STREAM.INFO.events" | requests], else: requests
  end

  defp stream_requests(component, stream) do
    stream_requests(jetstream_api_prefix(component), stream)
  end

  defp rule_requests(component) do
    if edge_site_id(component),
      do: rule_bucket_read_subjects("$JS.#{@hub_jetstream_domain}.API"),
      else: rule_bucket_read_subjects("$JS.API")
  end

  @doc "JetStream domain name of the hub broker for cross-leaf rule reads."
  @spec hub_jetstream_domain() :: String.t()
  def hub_jetstream_domain, do: @hub_jetstream_domain

  @doc "Dedicated NATS KV bucket name carrying compiled Zen rule bundles."
  @spec zen_rule_bucket() :: String.t()
  def zen_rule_bucket, do: @zen_rule_bucket

  @doc "Read-only JetStream API and flow-control subjects for the Zen rule bucket."
  @spec rule_bucket_read_subjects(String.t()) :: [String.t()]
  def rule_bucket_read_subjects(api_prefix) when is_binary(api_prefix) do
    rule_bucket_api_subjects(api_prefix) ++ ["$JS.FC.KV_#{@zen_rule_bucket}.>"]
  end

  defp rule_bucket_api_subjects(api_prefix) do
    stream = "KV_#{@zen_rule_bucket}"

    [
      "#{api_prefix}.STREAM.INFO.#{stream}",
      "#{api_prefix}.DIRECT.GET.#{stream}.>",
      "#{api_prefix}.CONSUMER.CREATE.#{stream}",
      "#{api_prefix}.CONSUMER.CREATE.#{stream}.>",
      "#{api_prefix}.CONSUMER.DELETE.#{stream}.>"
    ]
  end

  @doc "Dedicated NATS KV bucket name carrying gNMI desired target assignments."
  @spec gnmi_desired_bucket() :: String.t()
  def gnmi_desired_bucket, do: @gnmi_desired_bucket

  @doc "Dedicated NATS KV bucket name carrying gNMI 128-block HA leases."
  @spec gnmi_lease_bucket() :: String.t()
  def gnmi_lease_bucket, do: @gnmi_lease_bucket

  @doc "Read/watch JetStream API and flow-control subjects for the gNMI desired-state bucket."
  @spec gnmi_desired_bucket_read_subjects(String.t()) :: [String.t()]
  def gnmi_desired_bucket_read_subjects(api_prefix) when is_binary(api_prefix) do
    gnmi_desired_bucket_api_subjects(api_prefix) ++ ["$JS.FC.KV_#{@gnmi_desired_bucket}.>"]
  end

  defp gnmi_desired_bucket_api_subjects(api_prefix) do
    stream = "KV_#{@gnmi_desired_bucket}"

    [
      "#{api_prefix}.STREAM.INFO.#{stream}",
      "#{api_prefix}.DIRECT.GET.#{stream}.>",
      "#{api_prefix}.CONSUMER.CREATE.#{stream}",
      "#{api_prefix}.CONSUMER.CREATE.#{stream}.>",
      "#{api_prefix}.CONSUMER.DELETE.#{stream}.>"
    ]
  end

  @doc "Read/write/watch JetStream API and flow-control subjects for the gNMI block-lease bucket."
  @spec gnmi_block_leases_subjects(String.t()) :: [String.t()]
  def gnmi_block_leases_subjects(api_prefix) when is_binary(api_prefix) do
    stream = "KV_#{@gnmi_lease_bucket}"

    [
      "#{api_prefix}.STREAM.INFO.#{stream}",
      "#{api_prefix}.STREAM.CREATE.#{stream}",
      "#{api_prefix}.STREAM.UPDATE.#{stream}",
      "#{api_prefix}.DIRECT.GET.#{stream}.>",
      "#{api_prefix}.CONSUMER.CREATE.#{stream}",
      "#{api_prefix}.CONSUMER.CREATE.#{stream}.>",
      "#{api_prefix}.CONSUMER.DELETE.#{stream}.>",
      "$JS.FC.#{stream}.>"
    ]
  end

  defp gnmi_collector_permissions(component) do
    api_prefixes = Enum.uniq(["$JS.API", jetstream_api_prefix(component)])
    pool_id = gnmi_pool_id(component)

    stream_subjects =
      for prefix <- api_prefixes,
          stream <- ["metrics", "events"],
          subject <- stream_requests(prefix, stream),
          do: subject

    kv_subjects =
      api_prefixes
      |> Enum.flat_map(fn prefix ->
        gnmi_desired_bucket_read_subjects(prefix) ++ gnmi_block_leases_subjects(prefix)
      end)
      |> Enum.uniq()

    %{
      publish:
        [
          "metrics.v1.*.gnmi.>",
          "metrics.optical.dom",
          "events.ocsf.gnmi.v1",
          "events.v1.*.ocsf.gnmi",
          "serviceradar.control.gnmi.credentials.redeem",
          "serviceradar.control.gnmi.probe_replies.#{pool_id}.*",
          "$KV.#{@gnmi_lease_bucket}.>",
          "$JS.ACK.>",
          "_INBOX.>"
        ] ++
          stream_subjects ++
          kv_subjects,
      publish_deny: ["$KV.#{@gnmi_desired_bucket}.>"],
      subscribe: [
        "_INBOX.>",
        "serviceradar.control.gnmi.probe.#{pool_id}",
        "$KV.#{@gnmi_lease_bucket}.>"
      ]
    }
  end

  defp gnmi_pool_id(component) do
    collector = if is_map(component), do: Map.get(component, :collector)

    candidates = [
      Map.get(component, :pool_id),
      Map.get(component, "pool_id"),
      nested_value(component, :config_overrides, "pool_id", :pool_id),
      nested_value(component, :metadata, "pool_id", :pool_id),
      nested_value(component, :nats_permissions, "pool_id", :pool_id),
      nested_value(collector, :config_overrides, "pool_id", :pool_id),
      nested_value(collector, :metadata, "pool_id", :pool_id)
    ]

    Enum.find_value(candidates, "*", fn
      val when is_binary(val) ->
        case String.trim(val) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end)
  end

  defp nested_value(map, field, string_key, atom_key) when is_map(map) do
    case Map.get(map, field) do
      nested when is_map(nested) ->
        Map.get(nested, string_key) || Map.get(nested, atom_key)

      _ ->
        nil
    end
  end

  defp nested_value(_other, _field, _string_key, _atom_key), do: nil

  @doc "Stable JetStream domain for one edge site's independent persistence store."
  def jetstream_domain(edge_site_id) when is_binary(edge_site_id),
    do: "edge_" <> String.replace(edge_site_id, "-", "")

  defp edge_site_id(component) do
    case Map.get(component, :edge_site_id) do
      id when is_binary(id) ->
        case String.trim(id) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  @doc "One partition token, with the same byte escaping as snmp-trap."
  def trap_subjects(partition) when is_binary(partition) and partition != "" do
    token =
      for <<byte <- partition>>, into: "" do
        if byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte == ?- do
          <<byte>>
        else
          "_" <> Base.encode16(<<byte>>, case: :lower)
        end
      end

    ["traps.snmp.v1.#{token}.*", "metrics.trapd.*"]
  end

  def transport("log-collector"),
    do: %{
      subjects: ["logs.normalized.syslog", "logs.otel", "otel.traces.>", "otel.metrics.>"],
      stream: "events"
    }

  def transport("flow-collector"),
    do: %{subjects: ["flows.raw.netflow", "flows.raw.sflow"], stream: "flows"}

  def transport("bmp-collector"),
    do: %{
      subjects: ["arancini.updates.>", "arancini.peers.>", "arancini.routers.>"],
      stream: "ARANCINI_CAUSAL"
    }

  def transport("gnmi-collector"),
    do: %{
      subjects: [
        "metrics.v1.*.gnmi.>",
        "metrics.optical.dom",
        "events.ocsf.gnmi.>",
        "events.v1.*.ocsf.gnmi"
      ],
      stream: "events"
    }

  def transport("k8s-inventory"),
    do: %{
      subjects: ["inventory.k8s.public_endpoints", "inventory.k8s.nodes"],
      stream: "k8s_inventory"
    }

  def transport("trivy-sidecar"), do: %{subjects: ["trivy.report.>"], stream: "trivy_reports"}

  def transport(_), do: nil

  def snapshot(components, certificates, allowed) do
    components = Map.new(components, &{&1.component_id, &1})
    allowed = MapSet.new(allowed)

    for certificate <- certificates,
        MapSet.member?(allowed, certificate.fingerprint),
        certificate.role != "local_server",
        permissions = for_component(Map.fetch!(components, certificate.component_id)),
        permissions != nil,
        into: %{},
        do: {certificate.fingerprint, permissions}
  end
end
