defmodule ServiceRadar.AgentConfig.Compilers.VisibilityCompiler do
  @moduledoc """
  Compiler for host network visibility configuration.

  Emits passive fingerprint, DPI protocol, flow attribution, and process
  snapshot controls for host network visibility sidecars.
  """

  @behaviour ServiceRadar.AgentConfig.Compiler

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.TargetedProfileResolver
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.VisibilityProfile
  alias ServiceRadar.Inventory.VisibilityProfileSrqlTargetResolver, as: SrqlTargetResolver

  require Logger

  @default_sample_interval_ms 0

  @impl true
  def config_type, do: :visibility

  @impl true
  def source_resources do
    [VisibilityProfile]
  end

  @impl true
  def compile(_partition, _agent_id, opts \\ []) do
    actor = opts[:actor] || SystemActor.system(:visibility_compiler)
    device_uid = opts[:device_uid]

    case fetch_profile(device_uid, actor, opts) do
      {:ok, nil} ->
        {:ok, disabled_config(opts)}

      {:ok, profile} ->
        case resolve_device_ip(device_uid, actor, opts) do
          {:ok, device_ip} ->
            compile_resolved_profile(profile, device_ip, opts)

          # A failed device read is not "no IP": the disabled config returned
          # here would be cached by ConfigServer as this agent's config.
          {:error, reason} ->
            {:error, {:device_ip_resolution_failed, reason}}
        end

      # A failed profile read is not "no profile": returning the disabled
      # config here would be cached by ConfigServer as this agent's config.
      {:error, reason} ->
        {:error, {:profile_resolution_failed, reason}}
    end
  rescue
    error ->
      Logger.error("VisibilityCompiler: error compiling config - #{inspect(error)}")
      {:error, {:compilation_error, error}}
  end

  @impl true
  def validate(config) when is_map(config) do
    cond do
      not Map.has_key?(config, "enabled") ->
        {:error, "Config missing 'enabled' key"}

      not Map.has_key?(config, "device_bindings") ->
        {:error, "Config missing 'device_bindings' key"}

      not is_list(config["device_bindings"]) ->
        {:error, "Config 'device_bindings' must be a list"}

      true ->
        :ok
    end
  end

  defp compile_resolved_profile(profile, device_ip, opts) do
    if blank?(device_ip) do
      {:ok, disabled_config(opts)}
    else
      {:ok, compile_profile(profile, device_ip, opts)}
    end
  end

  @doc """
  Returns the visibility profile that applies to a device, or nil when none
  applies or the profiles could not be read (`compile/3` treats the latter as an
  error).
  """
  @spec resolve_profile(String.t() | nil, map(), keyword()) :: VisibilityProfile.t() | nil
  def resolve_profile(device_uid, actor, opts \\ []) do
    case fetch_profile(device_uid, actor, opts) do
      {:ok, profile} -> profile
      {:error, _reason} -> nil
    end
  end

  defp fetch_profile(device_uid, actor, opts) do
    TargetedProfileResolver.resolve(device_uid, actor,
      resolver: Keyword.get(opts, :profile_resolver, &SrqlTargetResolver.resolve_for_device/2),
      log_prefix: "VisibilityCompiler"
    )
  end

  @spec compile_profile(VisibilityProfile.t(), String.t(), keyword()) :: map()
  def compile_profile(%VisibilityProfile{} = profile, device_ip, opts \\ []) do
    binding = %{
      "ip" => device_ip,
      "profile_id" => to_string(profile.id || ""),
      "profile_name" => profile.name || "",
      "fingerprint" => normalize_fingerprint(profile.fingerprint),
      "dpi" => normalize_dpi(profile.dpi),
      "sample_interval_ms" => profile.sample_interval_ms || @default_sample_interval_ms
    }

    %{
      "enabled" => profile.enabled == true,
      "capture_interfaces" => capture_interfaces(profile, opts),
      "binary_overrides" => binary_overrides(opts),
      "device_bindings" => [binding],
      "dpi" => normalize_dpi(profile.dpi),
      "flow_attribution" => normalize_flow_attribution(profile.flow_attribution),
      "process_snapshot_interval_s" =>
        normalize_process_snapshot_interval(profile.process_snapshot_interval_s),
      "default_sample_interval_ms" => profile.sample_interval_ms || @default_sample_interval_ms
    }
  end

  @spec disabled_config(keyword()) :: map()
  def disabled_config(opts \\ []) do
    %{
      "enabled" => false,
      "capture_interfaces" => capture_interfaces(opts),
      "binary_overrides" => binary_overrides(opts),
      "device_bindings" => [],
      "dpi" => normalize_dpi(nil),
      "flow_attribution" => normalize_flow_attribution(nil),
      "process_snapshot_interval_s" => 0,
      "default_sample_interval_ms" => @default_sample_interval_ms
    }
  end

  defp resolve_device_ip(nil, _actor, _opts), do: {:ok, nil}

  defp resolve_device_ip(device_uid, actor, opts) when is_binary(device_uid) do
    resolver = Keyword.get(opts, :device_ip_resolver, &fetch_device_ip/2)

    case resolver.(device_uid, actor) do
      {:ok, ip} when is_binary(ip) ->
        {:ok, String.trim(ip)}

      {:ok, _} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_device_ip(device_uid, actor) do
    case Device.get_by_uid(device_uid, false, actor: actor) do
      {:ok, %Device{ip: ip}} -> {:ok, ip}
      {:ok, _} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_fingerprint(fingerprint) when is_map(fingerprint) do
    %{
      "tcp" => boolean_value(fingerprint, "tcp"),
      "tls" => boolean_value(fingerprint, "tls"),
      "http" => boolean_value(fingerprint, "http")
    }
  end

  defp normalize_fingerprint(_fingerprint) do
    %{"tcp" => true, "tls" => true, "http" => true}
  end

  defp normalize_dpi(dpi) when is_map(dpi) do
    protocols =
      normalize_dpi_protocols(Map.get(dpi, "protocols", Map.get(dpi, :protocols, [])), dpi)

    capture = Map.get(dpi, "capture", Map.get(dpi, :capture, %{}))

    %{
      "enabled" => Map.get(dpi, "enabled", Map.get(dpi, :enabled, protocols != [])) == true,
      "protocols" => protocols,
      "max_events_per_sec" =>
        non_neg_int(Map.get(dpi, "max_events_per_sec", Map.get(dpi, :max_events_per_sec, 0))),
      "cpu_budget_pct" =>
        dpi
        |> Map.get("cpu_budget_pct", Map.get(dpi, :cpu_budget_pct, 0))
        |> non_neg_int()
        |> min(100),
      "allow_passive_host_creation" =>
        Map.get(
          dpi,
          "allow_passive_host_creation",
          Map.get(dpi, :allow_passive_host_creation, false)
        ) == true,
      "capture" => normalize_capture_flags(capture)
    }
  end

  defp normalize_dpi(_dpi) do
    %{
      "enabled" => false,
      "protocols" => [],
      "max_events_per_sec" => 0,
      "cpu_budget_pct" => 0,
      "allow_passive_host_creation" => false,
      "capture" => normalize_capture_flags(nil)
    }
  end

  defp normalize_capture_flags(capture) when is_map(capture) do
    %{
      "dhcp_hostname" =>
        Map.get(capture, "dhcp_hostname", Map.get(capture, :dhcp_hostname, false)) == true,
      "dhcp_vendor_class" =>
        Map.get(capture, "dhcp_vendor_class", Map.get(capture, :dhcp_vendor_class, false)) == true,
      "http_uri" => Map.get(capture, "http_uri", Map.get(capture, :http_uri, false)) == true
    }
  end

  defp normalize_capture_flags(_capture) do
    %{"dhcp_hostname" => false, "dhcp_vendor_class" => false, "http_uri" => false}
  end

  defp non_neg_int(value) when is_integer(value) and value >= 0, do: value
  defp non_neg_int(_value), do: 0

  defp normalize_flow_attribution(flow_attribution) when is_map(flow_attribution) do
    %{
      "tcp" => boolean_value(flow_attribution, "tcp"),
      "udp" => boolean_value(flow_attribution, "udp"),
      "quic" => boolean_value(flow_attribution, "quic")
    }
  end

  defp normalize_flow_attribution(_flow_attribution) do
    %{"tcp" => false, "udp" => false, "quic" => false}
  end

  defp normalize_process_snapshot_interval(interval) when is_integer(interval) and interval > 0,
    do: interval

  defp normalize_process_snapshot_interval(_interval), do: 0

  @dpi_protocol_aliases %{
    "http" => "http1",
    "http/1" => "http1",
    "http/1.x" => "http1",
    "http1" => "http1",
    "http2" => "http2",
    "http/2" => "http2",
    "tls" => "tls",
    "dns" => "dns",
    "ssh" => "ssh",
    "ftp" => "ftp",
    "quic" => "quic",
    "mqtt" => "mqtt",
    "bittorrent" => "bittorrent",
    # Phase 1 IT/IoT passive classification dissectors
    "dhcp" => "dhcpv4_asset",
    "dhcpv4-asset" => "dhcpv4_asset",
    "dhcpv6-asset" => "dhcpv6_asset",
    "ssdp" => "ssdp_upnp",
    "ssdp-upnp" => "ssdp_upnp",
    "nbns" => "nbns_role",
    "nbns-role" => "nbns_role",
    "llmnr" => "llmnr_header",
    "llmnr-header" => "llmnr_header",
    "ipp" => "ipp_jetdirect",
    "jetdirect" => "ipp_jetdirect",
    "ipp-jetdirect" => "ipp_jetdirect",
    "rtsp" => "rtsp_onvif",
    "onvif" => "rtsp_onvif",
    "rtsp-onvif" => "rtsp_onvif",
    "sip" => "sip_sdp",
    "sdp" => "sip_sdp",
    "sip-sdp" => "sip_sdp",
    "snmp-passive" => "snmp_passive",
    # Phase 2 OT/ICS/BMS passive dissectors (opt-in, default off)
    "modbus-tcp" => "modbus_tcp",
    "ethernet-ip-cip" => "ethernet_ip_cip",
    "bacnet-ip" => "bacnet_ip",
    "s7comm" => "s7comm",
    "opc-ua" => "opc_ua",
    "dnp3" => "dnp3",
    "iec104" => "iec104",
    "profinet-dcp" => "profinet_dcp",
    "cea852-lonworks" => "cea852_lonworks"
  }
  @dpi_protocols @dpi_protocol_aliases |> Map.values() |> Enum.uniq()

  defp normalize_dpi_protocols(protocols, dpi) do
    explicit =
      protocols
      |> List.wrap()
      |> Enum.flat_map(&normalize_dpi_protocol/1)

    toggled =
      Enum.filter(@dpi_protocols, fn protocol ->
        Map.get(dpi, protocol) == true or
          Enum.any?(dpi, fn {key, value} -> to_string(key) == protocol and value == true end)
      end)

    Enum.uniq(explicit ++ toggled)
  end

  defp normalize_dpi_protocol(protocol) when is_binary(protocol) do
    key =
      protocol
      |> String.trim()
      |> String.downcase()
      |> String.replace("_", "-")

    case Map.fetch(@dpi_protocol_aliases, key) do
      {:ok, protocol} -> [protocol]
      :error -> []
    end
  end

  defp normalize_dpi_protocol(_protocol), do: []

  defp boolean_value(map, "tcp"), do: Map.get(map, "tcp", Map.get(map, :tcp, false)) == true
  defp boolean_value(map, "tls"), do: Map.get(map, "tls", Map.get(map, :tls, false)) == true
  defp boolean_value(map, "http"), do: Map.get(map, "http", Map.get(map, :http, false)) == true
  defp boolean_value(map, "udp"), do: Map.get(map, "udp", Map.get(map, :udp, false)) == true
  defp boolean_value(map, "quic"), do: Map.get(map, "quic", Map.get(map, :quic, false)) == true

  defp capture_interfaces(opts) do
    opts
    |> Keyword.get(:capture_interfaces, [])
    |> List.wrap()
    |> Enum.flat_map(fn
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: [], else: [trimmed]

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp capture_interfaces(%VisibilityProfile{} = profile, opts) do
    profile_interfaces =
      profile
      |> Map.get(:capture_interfaces, [])
      |> List.wrap()
      |> normalize_interfaces()

    case profile_interfaces do
      [] -> capture_interfaces(opts)
      interfaces -> interfaces
    end
  end

  defp normalize_interfaces(values) do
    values
    |> Enum.flat_map(fn
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: [], else: [trimmed]

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp binary_overrides(opts) do
    case Keyword.get(opts, :binary_override_path) do
      value when is_binary(value) ->
        path = String.trim(value)
        if path == "", do: %{}, else: %{"path" => path}

      _ ->
        %{}
    end
  end

  defp blank?(value), do: not is_binary(value) or String.trim(value) == ""
end
