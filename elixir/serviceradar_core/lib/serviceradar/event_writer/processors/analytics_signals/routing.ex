defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Routing do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Vulnerability

  @ocsf_vulnerability_finding_class_uid Schema.ocsf_vulnerability_finding_class_uid()

  def normalize_source(payload, subject) do
    %{
      "subject" => subject,
      "collector" => payload["collector"] || payload["source_collector"],
      "system" =>
        payload["source"] ||
          payload["provider"] ||
          "external"
    }
  end

  def source_identity(payload) do
    %{
      "device_uid" =>
        Fields.first_non_blank([
          payload["device_id"],
          payload["deviceId"],
          payload["router_id"],
          payload["routerId"]
        ]),
      "router_id" => Fields.first_non_blank([payload["router_id"], payload["routerId"]]),
      "router_ip" =>
        Fields.first_non_blank([
          payload["router_ip"],
          payload["routerIp"],
          payload["router_addr"],
          payload["device_ip"],
          payload["source_ip"]
        ]),
      "peer_ip" =>
        Fields.first_non_blank([
          payload["peer_ip"],
          payload["peerIp"],
          payload["peer_addr"],
          payload["src_ip"]
        ])
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  def routing_correlation(payload) do
    router_id =
      Fields.first_non_blank([
        payload["router_id"],
        payload["routerId"],
        payload["router_addr"],
        payload["device_id"],
        payload["deviceId"]
      ])

    router_ip =
      Fields.first_non_blank([
        payload["router_ip"],
        payload["routerIp"],
        payload["router_addr"],
        payload["device_ip"],
        payload["source_ip"]
      ])

    peer_ip =
      Fields.first_non_blank([
        payload["peer_ip"],
        payload["peerIp"],
        payload["peer_addr"],
        payload["src_ip"]
      ])

    peer_asn = Fields.normalize_int(payload["peer_asn"] || payload["peerAsn"])

    local_asn =
      Fields.normalize_int(
        payload["local_asn"] || payload["localAsn"] || payload["local_as"] || payload["asn"]
      )

    vrf = Fields.first_non_blank([payload["vrf"], payload["routing_instance"]])

    prefix =
      Fields.first_non_blank([
        payload["prefix"],
        payload["nlri"],
        payload["announced_prefix"],
        Fields.prefix_from_fields(payload)
      ])

    topology_keys =
      [router_id, router_ip, peer_ip, prefix]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    %{
      "router_id" => router_id,
      "router_ip" => router_ip,
      "peer_ip" => peer_ip,
      "peer_asn" => peer_asn,
      "local_asn" => local_asn,
      "vrf" => vrf,
      "prefix" => prefix,
      "topology_keys" => topology_keys
    }
  end

  def grouped_contexts(payload) when is_map(payload) do
    security_zones =
      payload
      |> list_or_scalar(["security_zones", "security_zone"])
      |> Enum.map(&Fields.build_context("security_zone", &1))

    bgp_prefix_groups =
      payload
      |> list_or_scalar(["bgp_prefix_groups", "bgp_prefix_group"])
      |> Enum.map(&Fields.build_context("bgp_prefix_group", &1))

    (security_zones ++ bgp_prefix_groups)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(&{&1["type"], &1["id"]})
  end

  defp list_or_scalar(payload, [list_key, scalar_key]) do
    cond do
      is_list(payload[list_key]) ->
        payload[list_key]

      is_binary(payload[scalar_key]) ->
        [payload[scalar_key]]

      true ->
        []
    end
  end

  def signal_domains(payload, signal_type) do
    case_result =
      case payload["signal_domains"] do
        values when is_list(values) ->
          Enum.map(values, &normalize_domain/1)

        _ ->
          [normalize_domain(payload["signal_domain"] || signal_type)]
      end

    normalized =
      case_result
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if normalized == [], do: ["unknown"], else: normalized
  end

  def maybe_inventory_vulnerability_domains(domains, signal_type, event_type, payload) do
    if inventory_vulnerability_signal?(signal_type, event_type, payload) do
      (["security", "inventory"] ++ domains)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
    else
      domains
    end
  end

  def maybe_hostile_ioc_exposure_domains(domains, signal_type, event_type, payload) do
    if hostile_ioc_exposure_signal?(signal_type, event_type, payload) do
      (["security", "inventory"] ++ domains)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
    else
      domains
    end
  end

  defp normalize_domain(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> case do
      "security" -> "security"
      "routing" -> "routing"
      "health" -> "health"
      "inventory" -> "inventory"
      "bmp" -> "routing"
      "siem" -> "security"
      "unknown" -> "unknown"
      "" -> nil
      _ -> "unknown"
    end
  end

  defp normalize_domain(_), do: nil

  def primary_domain(domains) when is_list(domains) do
    domains
    |> Enum.map(&{&1, domain_rank(&1)})
    |> Enum.max_by(fn {domain, rank} -> {rank, domain} end, fn -> {"unknown", 0} end)
  end

  defp domain_rank("security"), do: 3
  defp domain_rank("routing"), do: 2
  defp domain_rank("inventory"), do: 2
  defp domain_rank("health"), do: 1
  defp domain_rank(_), do: 0

  def source_signal_refs(payload) when is_map(payload) do
    [
      payload["event_id"],
      payload["id"],
      payload["eventId"],
      payload["alert_id"],
      payload["message_id"]
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def maybe_add_inventory_vulnerability_contexts(contexts, signal_type, event_type, payload) do
    if inventory_vulnerability_signal?(signal_type, event_type, payload) do
      (contexts ++ inventory_vulnerability_contexts(payload))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(&{&1["type"], &1["id"]})
    else
      contexts
    end
  end

  def inventory_vulnerability_signal?(normalized, payload) when is_map(normalized) do
    inventory_vulnerability_signal?(
      normalized["signal_type"],
      normalized["event_type"],
      payload
    )
  end

  def inventory_vulnerability_signal?(signal_type, event_type, payload) when is_map(payload) do
    normalized_event_type = Fields.normalize_event_type(event_type)
    finding_type = Fields.normalize_event_type(payload["finding_type"] || payload["findingType"])

    signal_type == "inventory" and
      (payload["class_uid"] == @ocsf_vulnerability_finding_class_uid or
         normalized_event_type in [
           "vulnerability",
           "vulnerability_match",
           "vulnerability_found",
           "vulnerability_finding",
           "vuln_match"
         ] or
         finding_type in ["vulnerability", "vulnerability_match", "vuln_match"])
  end

  def inventory_vulnerability_signal?(_, _, _), do: false

  def hostile_ioc_exposure_signal?(normalized, payload) when is_map(normalized) do
    hostile_ioc_exposure_signal?(
      normalized["signal_type"],
      normalized["event_type"],
      payload
    )
  end

  def hostile_ioc_exposure_signal?(signal_type, event_type, payload) when is_map(payload) do
    signal_type == "inventory" and
      Fields.normalize_event_type(event_type) in [
        "hostile_ioc_vulnerable_service",
        "hostile_ioc_on_vulnerable_service"
      ]
  end

  def hostile_ioc_exposure_signal?(_, _, _), do: false

  def source_identity_with_producer_key?(%{"series_key" => value}) when is_binary(value) do
    String.trim(value) != ""
  end

  def source_identity_with_producer_key?(_source_identity), do: false

  defp inventory_vulnerability_contexts(payload) do
    [
      Fields.build_context("cve", Vulnerability.vulnerability_id(payload)),
      Fields.build_context("package", Vulnerability.package_context_id(payload))
    ]
  end
end
