defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Fingerprints do
  @moduledoc false

  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadar.Inventory.ClassificationRulePack
  alias ServiceRadar.Inventory.DpiProtocolCatalog
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.MetadataGroups
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values

  @generic_device_types MapSet.new(~w(other unknown generic host))
  @authoritative_type_sources ~w(
    manual
    armis
    netbox
    proxmox
    unifi
    hypervisor_enrichment
    wifi_map
    camera_plugin
    endpoint_inventory
    mapper
    network_discovery
    snmp
    snmp_metrics
    snmp-metrics
  )

  @active_fingerprint_protocols [
    {"ssh", "SSH"},
    {"http", "HTTP"},
    {"smb", "SMB"},
    {"ftp", "FTP"},
    {"telnet", "Telnet"},
    {"smtp", "SMTP"},
    {"ntp", "NTP"},
    {"rdp", "RDP"},
    {"dns", "DNS"}
  ]

  @dpi_protocols [
    {"http1", "HTTP/1"},
    {"http2", "HTTP/2"},
    {"tls", "TLS"},
    {"dns", "DNS"},
    {"ssh", "SSH"},
    {"ftp", "FTP"},
    {"quic", "QUIC"},
    {"mqtt", "MQTT"},
    {"bittorrent", "BitTorrent"},
    {"dhcpv4_asset", "DHCPv4"},
    {"dhcpv6_asset", "DHCPv6"},
    {"ssdp_upnp", "SSDP/UPnP"},
    {"nbns_role", "NBNS"},
    {"llmnr_header", "LLMNR"},
    {"ipp_jetdirect", "IPP/JetDirect"},
    {"rtsp_onvif", "RTSP/ONVIF"},
    {"sip_sdp", "SIP/SDP"},
    {"snmp_passive", "SNMP (passive)"},
    {"modbus_tcp", "Modbus TCP"},
    {"ethernet_ip_cip", "EtherNet/IP CIP"},
    {"bacnet_ip", "BACnet/IP"},
    {"s7comm", "S7comm"},
    {"opc_ua", "OPC UA"},
    {"dnp3", "DNP3"},
    {"iec104", "IEC-104"},
    {"profinet_dcp", "PROFINET DCP"},
    {"cea852_lonworks", "CEA-852/LonWorks"},
    {"gnmi.candidate", "gNMI Candidate"}
  ]

  def passive_fingerprint_rows(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    nested = Values.metadata_lookup(metadata, "passive_fingerprint") || %{}
    os_payload = passive_os_payload(row, metadata)

    tcp_row =
      passive_protocol_row("TCP", passive_protocol_payload(metadata, nested, "tcp"), [
        MetadataGroups.metadata_item(
          "OS family",
          passive_value(metadata, nested, "tcp", "os_family")
        ),
        MetadataGroups.metadata_item("OS name", passive_value(metadata, nested, "tcp", "os_name")),
        MetadataGroups.metadata_item(
          "Signature",
          passive_value(metadata, nested, "tcp", "signature"),
          mono: true
        ),
        MetadataGroups.metadata_item(
          "Confidence",
          passive_value(metadata, nested, "tcp", "confidence")
        )
      ])

    os_row = passive_os_card(metadata, nested, os_payload, tcp_row)

    tcp_row =
      if is_nil(os_row) and not is_nil(tcp_row) do
        case MetadataGroups.metadata_item("OS source", Values.metadata_lookup(os_payload, "source")) do
          nil -> tcp_row
          source_item -> %{tcp_row | items: tcp_row.items ++ [source_item]}
        end
      else
        tcp_row
      end

    tls_row =
      passive_protocol_row("TLS", passive_protocol_payload(metadata, nested, "tls"), [
        MetadataGroups.metadata_item("JA4", passive_value(metadata, nested, "tls", "ja4"), mono: true),
        MetadataGroups.metadata_item("JA4S", passive_value(metadata, nested, "tls", "ja4s"), mono: true),
        MetadataGroups.metadata_item("SNI", passive_value(metadata, nested, "tls", "sni_redacted"))
      ])

    http_row =
      passive_protocol_row("HTTP", passive_protocol_payload(metadata, nested, "http"), [
        MetadataGroups.metadata_item("Server", passive_value(metadata, nested, "http", "server")),
        MetadataGroups.metadata_item(
          "User agent",
          passive_value(metadata, nested, "http", "user_agent")
        ),
        MetadataGroups.metadata_item(
          "Accept language",
          passive_value(metadata, nested, "http", "accept_language")
        )
      ])

    recog_rows = passive_recog_rows(metadata, nested)

    Enum.reject([os_row, tcp_row, tls_row, http_row | recog_rows], &is_nil/1)
  end

  def passive_fingerprint_rows(_row), do: []

  defp passive_os_card(metadata, nested, os_payload, tcp_row) do
    nested_os = passive_protocol_payload(metadata, nested, "os")

    family =
      passive_value(metadata, nested, "os", "family") ||
        if(is_nil(tcp_row), do: Values.metadata_lookup(os_payload, "family"))

    name =
      passive_value(metadata, nested, "os", "name") ||
        if(is_nil(tcp_row), do: Values.metadata_lookup(os_payload, "name"))

    version_range =
      passive_value(metadata, nested, "os", "version_range") ||
        if(is_nil(tcp_row),
          do:
            Values.metadata_lookup(os_payload, "version_range") ||
              Values.metadata_lookup(os_payload, "version")
        )

    confidence =
      passive_value(metadata, nested, "os", "confidence") ||
        if(is_nil(tcp_row), do: Values.metadata_lookup(os_payload, "confidence"))

    has_identity? = Enum.any?([family, name, version_range], &Values.metadata_present?/1)
    has_positive_confidence? = positive_confidence?(confidence)

    if has_identity? or has_positive_confidence? do
      items =
        Enum.reject(
          [
            MetadataGroups.metadata_item("OS family", family),
            MetadataGroups.metadata_item("OS name", name),
            MetadataGroups.metadata_item("Version range", version_range),
            MetadataGroups.metadata_item("Confidence", confidence),
            MetadataGroups.metadata_item("OS source", Values.metadata_lookup(os_payload, "source")),
            MetadataGroups.metadata_item(
              "Last observed",
              Values.metadata_timestamp(
                passive_value(metadata, nested, "os", "observed_at") ||
                  Values.metadata_lookup(os_payload, "observed_at")
              ),
              mono: true
            )
          ],
          &is_nil/1
        )

      %{
        protocol: "OS",
        source:
          Values.metadata_lookup(nested_os, "source") ||
            Values.metadata_lookup(metadata, "passive_fingerprint.source") ||
            Values.metadata_lookup(os_payload, "source"),
        items: items
      }
    end
  end

  defp passive_recog_rows(metadata, nested) do
    recog =
      case Values.metadata_lookup(nested, "recog") do
        map when is_map(map) -> map
        _ -> %{}
      end

    protocols = passive_recog_protocols(metadata, recog)
    default_source = Values.metadata_lookup(metadata, "passive_fingerprint.source")

    protocols
    |> Enum.map(fn {protocol, label} ->
      payload = passive_recog_protocol_payload(metadata, recog, protocol)
      product = passive_recog_value(metadata, payload, protocol, "product")
      version = passive_recog_value(metadata, payload, protocol, "version")
      os_family = passive_recog_value(metadata, payload, protocol, "os_family")

      items =
        Enum.reject(
          [
            MetadataGroups.metadata_item("Product", product),
            MetadataGroups.metadata_item("Version", version),
            MetadataGroups.metadata_item("OS family", os_family)
          ],
          &is_nil/1
        )

      if items != [] do
        %{
          protocol: "Recog #{label}",
          source: Values.metadata_lookup(payload, "source") || default_source,
          items: items
        }
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp passive_recog_protocols(metadata, recog) do
    known_set = MapSet.new(Enum.map(@active_fingerprint_protocols, &elem(&1, 0)))

    nested_keys =
      recog
      |> Map.keys()
      |> Enum.map(&normalize_protocol_key/1)
      |> Enum.reject(&is_nil/1)

    flat_keys =
      metadata
      |> Map.keys()
      |> Enum.flat_map(&passive_recog_flat_protocol/1)

    extras =
      (nested_keys ++ flat_keys)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(known_set, &1))
      |> Enum.sort()
      |> Enum.map(&{&1, dpi_protocol_label(&1)})

    @active_fingerprint_protocols ++ extras
  end

  defp passive_recog_flat_protocol(key) when is_binary(key) do
    prefix = "passive_fingerprint.recog."

    if String.starts_with?(key, prefix) do
      rest = String.replace_prefix(key, prefix, "")

      Enum.find_value([".product", ".version", ".os_family"], fn suffix ->
        if String.ends_with?(rest, suffix) do
          rest
          |> String.replace_suffix(suffix, "")
          |> normalize_protocol_key()
          |> List.wrap()
        end
      end) || []
    else
      []
    end
  end

  defp passive_recog_flat_protocol(_key), do: []

  defp passive_recog_protocol_payload(metadata, recog, protocol) do
    case Map.get(recog, protocol) ||
           Values.metadata_lookup(metadata, "passive_fingerprint.recog.#{protocol}") do
      payload when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp passive_recog_value(metadata, payload, protocol, key) do
    Values.metadata_lookup(payload, key) ||
      Values.metadata_lookup(metadata, "passive_fingerprint.recog.#{protocol}.#{key}")
  end

  defp positive_confidence?(value) when is_number(value), do: value > 0

  defp positive_confidence?(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {parsed, ""} -> parsed > 0
      _ -> false
    end
  end

  defp positive_confidence?(_value), do: false

  def active_fingerprint_summary(row) when is_map(row) do
    payload = active_os_payload(row)

    items =
      Enum.reject(
        [
          MetadataGroups.metadata_item("OS family", Values.metadata_lookup(payload, "family")),
          MetadataGroups.metadata_item("OS name", Values.metadata_lookup(payload, "name")),
          MetadataGroups.metadata_item("Version range", Values.metadata_lookup(payload, "version_range")),
          MetadataGroups.metadata_item("Confidence", Values.metadata_lookup(payload, "confidence")),
          MetadataGroups.metadata_item(
            "Last observed",
            Values.metadata_timestamp(Values.metadata_lookup(payload, "observed_at")),
            mono: true
          )
        ],
        &is_nil/1
      )

    %{source: Values.metadata_lookup(payload, "source"), items: items}
  end

  def active_fingerprint_summary(_row), do: %{source: nil, items: []}

  def active_fingerprint_rows(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    active = active_fingerprint_payload(row)
    recog = active_recog_payload(active)
    observed_at = active_observed_at(row, active)

    @active_fingerprint_protocols
    |> Enum.map(fn {protocol, label} ->
      active_protocol_row(
        label,
        active_protocol_payload(metadata, recog, protocol),
        metadata,
        protocol,
        observed_at
      )
    end)
    |> Enum.reject(&is_nil/1)
  end

  def active_fingerprint_rows(_row), do: []

  defp active_protocol_row(label, payload, metadata, protocol, observed_at) do
    product = active_value(metadata, payload, protocol, "product")
    version = active_value(metadata, payload, protocol, "version")
    os_family = active_value(metadata, payload, protocol, "os_family")
    vendor = active_value(metadata, payload, protocol, "vendor")

    if Enum.any?([product, version, os_family, vendor], &Values.metadata_present?/1) do
      %{
        protocol: label,
        port: Values.format_metadata_value(active_value(metadata, payload, protocol, "port")),
        product: Values.format_metadata_value(product),
        version: Values.format_metadata_value(version),
        os: active_os_label(os_family, vendor),
        source: Values.format_metadata_value(active_row_source(metadata, payload, protocol)),
        observed_at: Values.metadata_timestamp(active_observed_at(metadata, payload, protocol)) || observed_at
      }
    end
  end

  defp active_os_label(os_family, vendor) do
    [vendor, os_family]
    |> Enum.filter(&Values.metadata_present?/1)
    |> Enum.map_join(" / ", &Values.format_metadata_value/1)
    |> case do
      "" -> "—"
      value -> value
    end
  end

  defp active_fingerprint_payload(row) do
    metadata = Values.row_metadata(row)

    case Values.metadata_lookup(metadata, "active_fingerprint") do
      payload when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp active_recog_payload(active) when is_map(active) do
    case Values.metadata_lookup(active, "recog") do
      payload when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp active_protocol_payload(metadata, recog, protocol) do
    case Map.get(recog, protocol) || Values.metadata_lookup(metadata, "active_fingerprint.recog.#{protocol}") do
      payload when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp active_value(metadata, payload, protocol, key) do
    Values.metadata_lookup(payload, key) ||
      Values.metadata_lookup(metadata, "active_fingerprint.recog.#{protocol}.#{key}")
  end

  defp active_row_source(metadata, payload, protocol) do
    [
      active_value(metadata, payload, protocol, "source") ||
        Values.metadata_lookup(metadata, "active_fingerprint.source") ||
        "sweep_active",
      source_context("profile", active_source_context(metadata, payload, protocol, "profile_id")),
      source_context("sweep", active_source_context(metadata, payload, protocol, "sweep_cycle"))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" / ")
  end

  defp active_source_context(metadata, payload, protocol, key) do
    active_value(metadata, payload, protocol, key) ||
      active_value(metadata, payload, protocol, String.replace(key, "_id", "")) ||
      Values.metadata_lookup(metadata, "active_fingerprint.#{key}")
  end

  defp source_context(_label, nil), do: nil
  defp source_context(_label, ""), do: nil
  defp source_context(label, value), do: "#{label}: #{Values.format_metadata_value(value)}"

  defp active_observed_at(row, active) when is_map(row) do
    metadata = Values.row_metadata(row)

    Values.metadata_timestamp(Values.metadata_lookup(active, "observed_at")) ||
      Values.metadata_timestamp(Values.metadata_lookup(active_os_payload(row), "observed_at")) ||
      Values.metadata_timestamp(Values.metadata_lookup(metadata, "active_fingerprint.observed_at"))
  end

  defp active_observed_at(metadata, payload, protocol) do
    active_value(metadata, payload, protocol, "observed_at")
  end

  defp active_os_payload(row) do
    active = active_fingerprint_payload(row)
    os = Map.get(row, "os") || Map.get(row, "os_info") || %{}

    cond do
      is_map(Values.metadata_lookup(active, "os")) ->
        Values.metadata_lookup(active, "os")

      is_map(os) and is_map(Values.metadata_lookup(os, "active_fingerprint")) ->
        Values.metadata_lookup(os, "active_fingerprint")

      true ->
        %{}
    end
  end

  @dpi_suffixes [
    ".count",
    ".confidence",
    ".last_observed_at",
    ".first_observed_at",
    ".source",
    ".interface",
    ".profile_id",
    ".category"
  ]

  @doc """
  Extracts the bounded `metadata.classification_chain` decision chain map, or nil.
  """
  def classification_chain(row) when is_map(row) do
    metadata = Values.row_metadata(row)

    case Values.metadata_lookup(metadata, "classification_chain") do
      chain when is_map(chain) and map_size(chain) > 0 ->
        signals =
          chain
          |> Map.get("signals", [])
          |> List.wrap()
          |> Enum.filter(&is_map/1)
          |> Enum.take(ClassificationRulePack.max_chain_signals())

        Map.put(chain, "signals", signals)

      _ ->
        nil
    end
  end

  def classification_chain(_row), do: nil

  @doc """
  Returns override metadata when the device's canonical `type` comes from a
  higher-authority source (such as `mapper`, `snmp`, `manual`, `unifi`,
  `proxmox`, `netbox`, or `armis`) and disagrees with the passive
  classification guess.
  """
  def authoritative_type_override(row, classification) when is_map(row) and is_map(classification) do
    canonical_type = canonical_device_type(row)
    passive_class = normalize_passive_class(classification["device_class"])
    classification_source = normalize_token(classification["classification_source"])

    cond do
      is_nil(canonical_type) or is_nil(passive_class) ->
        nil

      classification_source == "manual" ->
        nil

      types_agree?(canonical_type, passive_class) ->
        nil

      true ->
        resolve_authoritative_source(row, canonical_type)
    end
  end

  def authoritative_type_override(_row, _classification), do: nil

  defp canonical_device_type(row) do
    raw =
      Map.get(row, "type") ||
        Map.get(row, :type) ||
        Map.get(row, "device_type") ||
        Map.get(row, :device_type)

    case raw do
      value when is_binary(value) ->
        trimmed = String.trim(value)

        if trimmed == "" or MapSet.member?(@generic_device_types, normalize_token(trimmed)) do
          nil
        else
          trimmed
        end

      _ ->
        nil
    end
  end

  defp normalize_passive_class(value) when is_binary(value) do
    normalized = normalize_token(value)
    if normalized in ["", "unknown"], do: nil, else: normalized
  end

  defp normalize_passive_class(_value), do: nil

  defp types_agree?(canonical_type, passive_class) do
    canonical_norm = normalize_token(canonical_type)
    {ocsf_type, _ocsf_type_id} = AssetClassification.ocsf_type_for_class(passive_class)
    ocsf_norm = normalize_token(ocsf_type)

    canonical_norm == passive_class or
      (ocsf_norm not in ["", "other", "unknown"] and canonical_norm == ocsf_norm)
  end

  defp resolve_authoritative_source(row, canonical_type) do
    provenance = Map.get(row, "attribute_provenance") || Map.get(row, :attribute_provenance) || %{}
    type_prov = Map.get(provenance, "type") || Map.get(provenance, :type)

    case type_prov do
      %{"source" => source, "strength" => strength}
      when is_integer(strength) and strength >= 3 ->
        build_override(source, strength, canonical_type)

      %{"strength" => strength} when is_integer(strength) ->
        nil

      _ ->
        sources =
          (Map.get(row, "discovery_sources") || Map.get(row, :discovery_sources) || [])
          |> List.wrap()
          |> Enum.filter(&is_binary/1)
          |> Enum.map(&String.downcase(String.trim(&1)))

        case Enum.find(@authoritative_type_sources, &(&1 in sources)) do
          nil -> nil
          source -> build_override(source, nil, canonical_type)
        end
    end
  end

  defp build_override(source, strength, canonical_type) do
    source_norm = if is_binary(source), do: String.downcase(String.trim(source)), else: ""
    source_label = format_source_label(source_norm)

    %{
      source: source_norm,
      source_label: source_label,
      strength: strength,
      type: canonical_type,
      label: "Overridden by #{source_label} (#{canonical_type})"
    }
  end

  defp format_source_label("mapper"), do: "Mapper"
  defp format_source_label("snmp"), do: "SNMP"
  defp format_source_label("snmp_metrics"), do: "SNMP"
  defp format_source_label("snmp-metrics"), do: "SNMP"
  defp format_source_label("network_discovery"), do: "Network Discovery"
  defp format_source_label("manual"), do: "Manual"
  defp format_source_label("unifi"), do: "UniFi"
  defp format_source_label("proxmox"), do: "Proxmox"
  defp format_source_label("netbox"), do: "NetBox"
  defp format_source_label("armis"), do: "Armis"
  defp format_source_label("hypervisor_enrichment"), do: "Hypervisor"
  defp format_source_label("wifi_map"), do: "WiFi Map"
  defp format_source_label("camera_plugin"), do: "Camera"
  defp format_source_label("endpoint_inventory"), do: "Endpoint Inventory"

  defp format_source_label(source) when is_binary(source) and source != "" do
    source
    |> String.split(["_", "-"], trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp format_source_label(_source), do: "Authoritative source"

  defp normalize_token(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end

  defp normalize_token(_value), do: ""

  @doc """
  Returns the normalized passive OS ensemble card data, or nil when absent.
  """
  def passive_os_ensemble(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    nested = Values.metadata_lookup(metadata, "passive_fingerprint") || %{}
    os_payload = passive_os_payload(row, metadata)
    nested_os = passive_protocol_payload(metadata, nested, "os")

    family =
      passive_value(metadata, nested, "os", "family") ||
        Values.metadata_lookup(os_payload, "family") ||
        passive_value(metadata, nested, "tcp", "os_family")

    name =
      passive_value(metadata, nested, "os", "name") ||
        Values.metadata_lookup(os_payload, "name") ||
        passive_value(metadata, nested, "tcp", "os_name")

    version_range =
      passive_value(metadata, nested, "os", "version_range") ||
        Values.metadata_lookup(os_payload, "version_range") ||
        Values.metadata_lookup(os_payload, "version")

    confidence =
      passive_value(metadata, nested, "os", "confidence") ||
        Values.metadata_lookup(os_payload, "confidence") ||
        passive_value(metadata, nested, "tcp", "confidence")

    agreement_count =
      passive_value(metadata, nested, "os", "agreement_count") ||
        Values.metadata_lookup(os_payload, "agreement_count")

    disagreement =
      case passive_value(metadata, nested, "os", "disagreement") do
        nil -> Values.metadata_lookup(os_payload, "disagreement") == true
        val -> val == true
      end

    observed_at =
      Values.metadata_timestamp(
        passive_value(metadata, nested, "os", "observed_at") ||
          Values.metadata_lookup(os_payload, "observed_at")
      )

    source =
      Values.metadata_lookup(nested_os, "source") ||
        Values.metadata_lookup(os_payload, "source") ||
        Values.metadata_lookup(metadata, "passive_fingerprint.source")

    if Enum.any?([family, name, version_range], &Values.metadata_present?/1) or
         positive_confidence?(confidence) do
      %{
        family: family,
        name: name,
        version_range: version_range,
        confidence: confidence,
        agreement_count: agreement_count,
        disagreement: disagreement,
        source: source,
        observed_at: observed_at
      }
    end
  end

  def passive_os_ensemble(_row), do: nil

  @doc """
  Extracts JA4 / JA4S (read-if-present) / HASSH / HTTP / TCP passive fingerprint
  pivot details for structured Device Details rendering.
  """
  def passive_fingerprint_pivots(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    nested = Values.metadata_lookup(metadata, "passive_fingerprint") || %{}

    ja4 = passive_value(metadata, nested, "tls", "ja4")
    ja4s = passive_value(metadata, nested, "tls", "ja4s")
    sni = passive_value(metadata, nested, "tls", "sni_redacted")
    hassh = passive_value(metadata, nested, "ssh", "hassh")
    hassh_server = passive_value(metadata, nested, "ssh", "hassh_server")

    p0f_sig =
      passive_value(metadata, nested, "tcp", "p0f_signature") ||
        passive_value(metadata, nested, "tcp", "signature")

    http_server = passive_value(metadata, nested, "http", "server")
    http_ua = passive_value(metadata, nested, "http", "user_agent")

    entries =
      [
        {ja4, %{label: "JA4", value: ja4, pivot_prefix: "ja4", mono: true}},
        {ja4s, %{label: "JA4S", value: ja4s, pivot_prefix: "ja4s", mono: true}},
        {sni, %{label: "TLS SNI", value: sni, pivot_prefix: nil, mono: false}},
        {hassh, %{label: "HASSH", value: hassh, pivot_prefix: "hassh", mono: true}},
        {hassh_server, %{label: "HASSH Server", value: hassh_server, pivot_prefix: nil, mono: true}},
        {p0f_sig, %{label: "p0f Signature", value: p0f_sig, pivot_prefix: nil, mono: true}},
        {http_server, %{label: "HTTP Server", value: http_server, pivot_prefix: nil, mono: false}},
        {http_ua, %{label: "HTTP User-Agent", value: http_ua, pivot_prefix: nil, mono: false}}
      ]
      |> Enum.filter(fn {raw, _entry} -> Values.metadata_present?(raw) end)
      |> Enum.map(&elem(&1, 1))

    entries
  end

  def passive_fingerprint_pivots(_row), do: []

  @doc """
  Returns structured passive Recog banner-match rows for table rendering.
  """
  def passive_recog_table_rows(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    nested = Values.metadata_lookup(metadata, "passive_fingerprint") || %{}

    recog =
      case Values.metadata_lookup(nested, "recog") do
        map when is_map(map) -> map
        _ -> %{}
      end

    default_source = Values.metadata_lookup(metadata, "passive_fingerprint.source")

    metadata
    |> passive_recog_protocols(recog)
    |> Enum.flat_map(fn {protocol, label} ->
      payload = passive_recog_protocol_payload(metadata, recog, protocol)
      product = passive_recog_value(metadata, payload, protocol, "product")
      version = passive_recog_value(metadata, payload, protocol, "version")
      os_family = passive_recog_value(metadata, payload, protocol, "os_family")
      observed_at = passive_recog_value(metadata, payload, protocol, "observed_at")

      if Enum.any?([product, version, os_family], &Values.metadata_present?/1) do
        [
          %{
            protocol: label,
            product: Values.format_metadata_value(product),
            version: Values.format_metadata_value(version),
            os_family: Values.format_metadata_value(os_family),
            source: Values.metadata_lookup(payload, "source") || default_source,
            observed_at: Values.metadata_timestamp(observed_at)
          }
        ]
      else
        []
      end
    end)
  end

  def passive_recog_table_rows(_row), do: []

  @doc """
  Extracts DHCP Option 12/60/PRL identity attributes and randomized-MAC warning flag.
  """
  def dhcp_identity_attributes(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    nested = Values.metadata_lookup(metadata, "passive_fingerprint") || %{}
    dhcp = passive_protocol_payload(metadata, nested, "dhcp")
    mac = Map.get(row, "mac") || Map.get(row, :mac)

    hostname = passive_value(metadata, nested, "dhcp", "hostname")
    vendor_class = passive_value(metadata, nested, "dhcp", "vendor_class")
    message_type = passive_value(metadata, nested, "dhcp", "message_type")
    prl = passive_value(metadata, nested, "dhcp", "parameter_request_list")
    option_order = passive_value(metadata, nested, "dhcp", "option_order")
    observed_at = Values.metadata_timestamp(passive_value(metadata, nested, "dhcp", "observed_at"))
    source = Values.metadata_lookup(dhcp, "source") || Values.metadata_lookup(metadata, "passive_fingerprint.source")

    mac_randomized? =
      passive_value(metadata, nested, "dhcp", "mac_randomized") == true or
        Values.metadata_lookup(metadata, "mac_randomized") == true or
        (is_binary(mac) and Mac.locally_administered_mac?(mac))

    has_dhcp? =
      Enum.any?([hostname, vendor_class, message_type, prl, option_order], &Values.metadata_present?/1)

    if has_dhcp? or mac_randomized? do
      %{
        hostname: hostname,
        vendor_class: vendor_class,
        message_type: message_type,
        parameter_request_list: prl,
        option_order: option_order,
        observed_at: observed_at,
        source: source,
        mac: mac,
        mac_randomized: mac_randomized?
      }
    end
  end

  def dhcp_identity_attributes(_row), do: nil

  @doc """
  Dynamic multi-protocol DPI table rows enriched with `DpiProtocolCatalog`
  labels, categories, sensitivity tags, and SRQL peer drilldown queries.
  """
  def dpi_table_rows(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    nested = Values.metadata_lookup(metadata, "dpi") || %{}

    metadata
    |> dpi_observed_protocols(nested)
    |> Enum.flat_map(fn {protocol, _label} ->
      payload = dpi_protocol_payload(nested, protocol)
      count = dpi_value(metadata, nested, protocol, "count")
      confidence = dpi_value(metadata, nested, protocol, "confidence")
      last_observed_at = Values.metadata_timestamp(dpi_value(metadata, nested, protocol, "last_observed_at"))
      source = Values.metadata_lookup(payload, "source") || Values.metadata_lookup(metadata, "dpi.source")
      interface = Values.metadata_lookup(payload, "interface") || Values.metadata_lookup(metadata, "dpi.interface")

      if Enum.any?([count, confidence, last_observed_at], &Values.metadata_present?/1) do
        entry = DpiProtocolCatalog.lookup(protocol)

        [
          %{
            protocol: entry.key,
            label: entry.label,
            category: entry.category,
            sensitivity: entry.sensitivity,
            count: count,
            confidence: confidence,
            source: source,
            interface: interface,
            last_observed_at: last_observed_at,
            drilldown_query: "in:devices dpi_protocol:#{entry.key}"
          }
        ]
      else
        []
      end
    end)
  end

  def dpi_table_rows(_row), do: []

  def dpi_rows(row) when is_map(row) do
    metadata = Values.row_metadata(row)
    nested = Values.metadata_lookup(metadata, "dpi") || %{}

    metadata
    |> dpi_observed_protocols(nested)
    |> Enum.map(fn {protocol, label} ->
      dpi_protocol_row(
        label,
        dpi_protocol_payload(nested, protocol),
        [
          MetadataGroups.metadata_item("Count", dpi_value(metadata, nested, protocol, "count")),
          MetadataGroups.metadata_item(
            "Confidence",
            dpi_value(metadata, nested, protocol, "confidence")
          ),
          MetadataGroups.metadata_item(
            "Last observed",
            Values.metadata_timestamp(dpi_value(metadata, nested, protocol, "last_observed_at")),
            mono: true
          )
        ],
        metadata
      )
    end)
    |> Enum.reject(&is_nil/1)
  end

  def dpi_rows(_row), do: []

  defp dpi_observed_protocols(metadata, nested) do
    nested_keys =
      nested
      |> Map.keys()
      |> Enum.map(&normalize_protocol_key/1)
      |> Enum.reject(&is_nil/1)

    flat_keys =
      metadata
      |> Map.keys()
      |> Enum.flat_map(&dpi_flat_protocol_from_key/1)

    observed = MapSet.new(nested_keys ++ flat_keys)

    known_ordered =
      @dpi_protocols
      |> Enum.filter(fn {key, _label} -> MapSet.member?(observed, key) end)
      |> Enum.map(fn {key, _label} -> {key, DpiProtocolCatalog.label_for(key)} end)

    known_set = MapSet.new(Enum.map(@dpi_protocols, &elem(&1, 0)))

    extras =
      observed
      |> Enum.reject(&MapSet.member?(known_set, &1))
      |> Enum.sort()
      |> Enum.map(&{&1, DpiProtocolCatalog.label_for(&1)})

    known_ordered ++ extras
  end

  defp dpi_flat_protocol_from_key(key) when is_binary(key) do
    prefix = "dpi."

    if String.starts_with?(key, prefix) do
      rest = String.replace_prefix(key, prefix, "")

      Enum.find_value(@dpi_suffixes, fn suffix ->
        if String.ends_with?(rest, suffix) do
          rest
          |> String.replace_suffix(suffix, "")
          |> normalize_protocol_key()
          |> List.wrap()
        end
      end) || []
    else
      []
    end
  end

  defp dpi_flat_protocol_from_key(_key), do: []

  defp normalize_protocol_key(key) when is_binary(key) do
    case key |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_protocol_key(key) when is_atom(key), do: key |> Atom.to_string() |> normalize_protocol_key()

  defp normalize_protocol_key(_key), do: nil

  defp dpi_protocol_label("gnmi.candidate"), do: "gNMI Candidate"

  defp dpi_protocol_label(protocol) do
    protocol
    |> String.split([".", "_", "-"], trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp passive_protocol_row(protocol, payload, items) do
    items = Enum.reject(items, &is_nil/1)

    if items == [] do
      nil
    else
      %{
        protocol: protocol,
        source: Values.metadata_lookup(payload, "source"),
        items: items
      }
    end
  end

  defp dpi_protocol_row(protocol, payload, items, metadata) do
    items = Enum.reject(items, &is_nil/1)

    if items == [] do
      nil
    else
      %{
        protocol: protocol,
        source: Values.metadata_lookup(payload, "source") || Values.metadata_lookup(metadata, "dpi.source"),
        items: items
      }
    end
  end

  defp dpi_protocol_payload(nested, protocol) when is_map(nested) do
    case Map.get(nested, protocol) || Map.get(nested, dpi_protocol_atom(protocol)) do
      payload when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp dpi_protocol_atom("http1"), do: :http1
  defp dpi_protocol_atom("http2"), do: :http2
  defp dpi_protocol_atom("tls"), do: :tls
  defp dpi_protocol_atom("dns"), do: :dns
  defp dpi_protocol_atom("ssh"), do: :ssh
  defp dpi_protocol_atom("ftp"), do: :ftp
  defp dpi_protocol_atom("quic"), do: :quic
  defp dpi_protocol_atom("mqtt"), do: :mqtt
  defp dpi_protocol_atom("bittorrent"), do: :bittorrent
  defp dpi_protocol_atom(_), do: nil

  defp dpi_value(metadata, nested, protocol, key) do
    Values.metadata_lookup(dpi_protocol_payload(nested, protocol), key) ||
      Values.metadata_lookup(metadata, "dpi.#{protocol}.#{key}")
  end

  defp passive_protocol_payload(_metadata, nested, protocol) when is_map(nested) do
    case Map.get(nested, protocol) || Map.get(nested, passive_protocol_atom(protocol)) do
      payload when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp passive_protocol_atom("tcp"), do: :tcp
  defp passive_protocol_atom("tls"), do: :tls
  defp passive_protocol_atom("ssh"), do: :ssh
  defp passive_protocol_atom("http"), do: :http
  defp passive_protocol_atom("os"), do: :os
  defp passive_protocol_atom("recog"), do: :recog
  defp passive_protocol_atom("dhcp"), do: :dhcp
  defp passive_protocol_atom(_), do: nil

  defp passive_value(metadata, nested, protocol, key) do
    Values.metadata_lookup(passive_protocol_payload(metadata, nested, protocol), key) ||
      Values.metadata_lookup(metadata, "passive_fingerprint.#{protocol}.#{key}")
  end

  defp passive_os_payload(row, metadata) do
    os = Map.get(row, "os") || Map.get(row, "os_info") || %{}

    case os do
      %{} = os_map -> Values.metadata_lookup(os_map, "passive_fingerprint") || %{}
      _ -> Values.metadata_lookup(metadata, "os.passive_fingerprint") || %{}
    end
  end
end
