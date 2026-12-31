defmodule ServiceRadar.Inventory.DpiProtocolCatalog do
  @moduledoc """
  Canonical catalog of observed L7 DPI protocol identifiers.

  Maps known protocol keys to display labels, functional categories (`it`,
  `management`, `iot_media`, `ot_ics`, `discovery`, `other`), and segment
  sensitivity classes (`standard`, `elevated`, `critical`).

  Unknown protocol keys matching `[a-z0-9_.-]{1,48}` (excluding leading/trailing
  dots or consecutive dots) degrade safely to category `"other"` and sensitivity
  `"standard"` with a sanitized title-cased label.
  """

  @type category :: String.t()
  @type sensitivity :: String.t()
  @type entry :: %{
          key: String.t(),
          label: String.t(),
          category: category(),
          sensitivity: sensitivity()
        }

  @valid_key_regex ~r/\A[a-z0-9_.-]{1,48}\z/

  @categories ~w(it management iot_media ot_ics discovery other)

  @entries %{
    "http1" => %{key: "http1", label: "HTTP/1", category: "it", sensitivity: "standard"},
    "http2" => %{key: "http2", label: "HTTP/2", category: "it", sensitivity: "standard"},
    "tls" => %{key: "tls", label: "TLS", category: "it", sensitivity: "standard"},
    "dns" => %{key: "dns", label: "DNS", category: "it", sensitivity: "standard"},
    "ssh" => %{key: "ssh", label: "SSH", category: "management", sensitivity: "elevated"},
    "ftp" => %{key: "ftp", label: "FTP", category: "it", sensitivity: "elevated"},
    "quic" => %{key: "quic", label: "QUIC", category: "it", sensitivity: "standard"},
    "mqtt" => %{key: "mqtt", label: "MQTT", category: "iot_media", sensitivity: "standard"},
    "bittorrent" => %{
      key: "bittorrent",
      label: "BitTorrent",
      category: "it",
      sensitivity: "elevated"
    },
    "dhcp" => %{key: "dhcp", label: "DHCP", category: "discovery", sensitivity: "standard"},
    "dhcpv6" => %{key: "dhcpv6", label: "DHCPv6", category: "discovery", sensitivity: "standard"},
    "dhcpv4_asset" => %{
      key: "dhcpv4_asset",
      label: "DHCPv4",
      category: "discovery",
      sensitivity: "standard"
    },
    "dhcpv6_asset" => %{
      key: "dhcpv6_asset",
      label: "DHCPv6",
      category: "discovery",
      sensitivity: "standard"
    },
    "gnmi.candidate" => %{
      key: "gnmi.candidate",
      label: "gNMI Candidate",
      category: "management",
      sensitivity: "elevated"
    },
    "snmp_passive" => %{
      key: "snmp_passive",
      label: "SNMP (passive)",
      category: "management",
      sensitivity: "elevated"
    },
    "ssdp_upnp" => %{
      key: "ssdp_upnp",
      label: "SSDP/UPnP",
      category: "discovery",
      sensitivity: "standard"
    },
    "nbns_role" => %{
      key: "nbns_role",
      label: "NBNS",
      category: "discovery",
      sensitivity: "standard"
    },
    "llmnr_header" => %{
      key: "llmnr_header",
      label: "LLMNR",
      category: "discovery",
      sensitivity: "standard"
    },
    "rtsp_onvif" => %{
      key: "rtsp_onvif",
      label: "RTSP/ONVIF",
      category: "iot_media",
      sensitivity: "standard"
    },
    "ipp_jetdirect" => %{
      key: "ipp_jetdirect",
      label: "IPP/JetDirect",
      category: "iot_media",
      sensitivity: "standard"
    },
    "sip_sdp" => %{
      key: "sip_sdp",
      label: "SIP/SDP",
      category: "iot_media",
      sensitivity: "standard"
    },
    "modbus_tcp" => %{
      key: "modbus_tcp",
      label: "Modbus TCP",
      category: "ot_ics",
      sensitivity: "critical"
    },
    "bacnet_ip" => %{
      key: "bacnet_ip",
      label: "BACnet/IP",
      category: "ot_ics",
      sensitivity: "critical"
    },
    "s7comm" => %{key: "s7comm", label: "S7comm", category: "ot_ics", sensitivity: "critical"},
    "dnp3" => %{key: "dnp3", label: "DNP3", category: "ot_ics", sensitivity: "critical"},
    "enip" => %{key: "enip", label: "EtherNet/IP", category: "ot_ics", sensitivity: "critical"},
    "ethernet_ip_cip" => %{
      key: "ethernet_ip_cip",
      label: "EtherNet/IP CIP",
      category: "ot_ics",
      sensitivity: "critical"
    },
    "opcua" => %{key: "opcua", label: "OPC UA", category: "ot_ics", sensitivity: "critical"},
    "opc_ua" => %{key: "opc_ua", label: "OPC UA", category: "ot_ics", sensitivity: "critical"},
    "iec104" => %{key: "iec104", label: "IEC-104", category: "ot_ics", sensitivity: "critical"},
    "profinet" => %{
      key: "profinet",
      label: "PROFINET",
      category: "ot_ics",
      sensitivity: "critical"
    },
    "profinet_dcp" => %{
      key: "profinet_dcp",
      label: "PROFINET DCP",
      category: "ot_ics",
      sensitivity: "critical"
    },
    "cea852_lonworks" => %{
      key: "cea852_lonworks",
      label: "CEA-852/LonWorks",
      category: "ot_ics",
      sensitivity: "critical"
    }
  }

  @doc "All supported protocol category identifiers."
  @spec categories() :: [category()]
  def categories, do: @categories

  @doc "All statically registered catalog entries keyed by protocol string."
  @spec all() :: %{optional(String.t()) => entry()}
  def all, do: @entries

  @doc "Sorted list of all statically registered protocol keys."
  @spec known_keys() :: [String.t()]
  def known_keys, do: @entries |> Map.keys() |> Enum.sort()

  @doc "Returns true if `key` is a valid normalized DPI protocol identifier."
  @spec valid_key?(term()) :: boolean()
  def valid_key?(key) when is_binary(key) do
    Regex.match?(@valid_key_regex, key) and
      not String.starts_with?(key, ".") and
      not String.ends_with?(key, ".") and
      not String.contains?(key, "..")
  end

  def valid_key?(_key), do: false

  @doc "Normalizes and validates a raw protocol key without allocating atoms."
  @spec normalize_key(term()) :: {:ok, String.t()} | :error
  def normalize_key(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    if valid_key?(normalized), do: {:ok, normalized}, else: :error
  end

  def normalize_key(value) when is_atom(value) and not is_nil(value) do
    value |> Atom.to_string() |> normalize_key()
  end

  def normalize_key(_value), do: :error

  @doc """
  Looks up catalog metadata for `protocol`.

  Returns the static entry for known protocols or a safe dynamic fallback
  (`category: "other"`, `sensitivity: "standard"`) for valid unknown keys.
  """
  @spec lookup(term()) :: entry()
  def lookup(protocol) do
    case normalize_key(protocol) do
      {:ok, key} ->
        Map.get(@entries, key) ||
          %{
            key: key,
            label: sanitize_label(key),
            category: "other",
            sensitivity: "standard"
          }

      :error ->
        %{
          key: "unknown",
          label: "Unknown",
          category: "other",
          sensitivity: "standard"
        }
    end
  end

  @doc "Returns the display label for `protocol`."
  @spec label_for(term()) :: String.t()
  def label_for(protocol), do: lookup(protocol).label

  @doc "Returns the category for `protocol`."
  @spec category_for(term()) :: category()
  def category_for(protocol), do: lookup(protocol).category

  @doc "Returns the segment sensitivity class for `protocol`."
  @spec sensitivity_for(term()) :: sensitivity()
  def sensitivity_for(protocol), do: lookup(protocol).sensitivity

  @doc "Returns true when `protocol` belongs to the `ot_ics` category."
  @spec ot_ics?(term()) :: boolean()
  def ot_ics?(protocol), do: category_for(protocol) == "ot_ics"

  @doc "Returns true when `protocol` is a sensitive management protocol."
  @spec sensitive_management?(term()) :: boolean()
  def sensitive_management?(protocol) do
    entry = lookup(protocol)
    entry.category == "management" and entry.sensitivity in ["elevated", "critical"]
  end

  defp sanitize_label(key) do
    key
    |> String.split([".", "_", "-"], trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
    |> case do
      "" -> "Unknown"
      label -> label
    end
  end
end
