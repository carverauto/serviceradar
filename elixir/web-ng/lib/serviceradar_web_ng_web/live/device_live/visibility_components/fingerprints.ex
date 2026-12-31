defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Fingerprints do
  @moduledoc false

  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.MetadataGroups
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values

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
    known_set = MapSet.new(Enum.map(@dpi_protocols, &elem(&1, 0)))

    nested_keys =
      nested
      |> Map.keys()
      |> Enum.map(&normalize_protocol_key/1)
      |> Enum.reject(&is_nil/1)

    flat_keys =
      metadata
      |> Map.keys()
      |> Enum.flat_map(&dpi_flat_protocol_from_key/1)

    extras =
      (nested_keys ++ flat_keys)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(known_set, &1))
      |> Enum.sort()
      |> Enum.map(&{&1, dpi_protocol_label(&1)})

    @dpi_protocols ++ extras
  end

  defp dpi_flat_protocol_from_key(key) when is_binary(key) do
    prefix = "dpi."

    if String.starts_with?(key, prefix) do
      rest = String.replace_prefix(key, prefix, "")

      Enum.find_value([".count", ".confidence", ".last_observed_at"], fn suffix ->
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
  defp passive_protocol_atom("http"), do: :http
  defp passive_protocol_atom("os"), do: :os
  defp passive_protocol_atom("recog"), do: :recog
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
