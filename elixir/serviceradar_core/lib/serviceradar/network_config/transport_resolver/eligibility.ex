defmodule ServiceRadar.NetworkConfig.TransportResolver.Eligibility do
  @moduledoc """
  Endpoint binding, positive YANG model/origin verification, and profile/device
  write-eligibility checks for `ServiceRadar.NetworkConfig.TransportResolver`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.TargetResolver

  @openconfig_root_models %{
    "aaa" => ["openconfig-aaa", "openconfig-system"],
    "acl" => ["openconfig-acl"],
    "aft" => ["openconfig-aft", "openconfig-network-instance"],
    "alarms" => ["openconfig-alarms", "openconfig-system"],
    "bfd" => ["openconfig-bfd"],
    "bgp" => ["openconfig-bgp", "openconfig-network-instance"],
    "components" => ["openconfig-platform"],
    "interfaces" => ["openconfig-interfaces"],
    "isis" => ["openconfig-isis", "openconfig-network-instance"],
    "keychain" => ["openconfig-keychain"],
    "lacp" => ["openconfig-lacp"],
    "lldp" => ["openconfig-lldp"],
    "local-routing" => ["openconfig-local-routing", "openconfig-network-instance"],
    "macsec" => ["openconfig-macsec"],
    "mpls" => ["openconfig-mpls", "openconfig-network-instance"],
    "network-instances" => ["openconfig-network-instance"],
    "ospf" => ["openconfig-ospfv2", "openconfig-ospfv3", "openconfig-network-instance"],
    "platform" => ["openconfig-platform"],
    "policy-forwarding" => ["openconfig-policy-forwarding", "openconfig-network-instance"],
    "probes" => ["openconfig-probes"],
    "qos" => ["openconfig-qos"],
    "relay-agent" => ["openconfig-relay-agent"],
    "routing-policy" => ["openconfig-routing-policy"],
    "sampling" => ["openconfig-sampling", "openconfig-sampling-sflow"],
    "stp" => ["openconfig-spanning-tree"],
    "system" => ["openconfig-system"],
    "telemetry" => ["openconfig-telemetry"],
    "vlans" => ["openconfig-vlan"]
  }

  @spec parse_endpoint_port(String.t() | nil) :: pos_integer() | nil
  def parse_endpoint_port(endpoint) when is_binary(endpoint) do
    case Regex.run(~r/:(\d+)\z/, String.trim(endpoint)) do
      [_, port_str] ->
        case Integer.parse(port_str) do
          {port, ""} when port in 1..65_535 -> port
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def parse_endpoint_port(_), do: nil

  @spec parse_endpoint_host(String.t() | nil) :: String.t() | nil
  def parse_endpoint_host(endpoint) when is_binary(endpoint) do
    trimmed = String.trim(endpoint)

    cond do
      trimmed == "" ->
        nil

      String.starts_with?(trimmed, "[") ->
        case Regex.run(~r/\A\[([^\]]+)\](?::\d+)?\z/, trimmed) do
          [_, host] -> normalize_host(host)
          _ -> nil
        end

      true ->
        case Regex.run(~r/\A([^:]+):\d+\z/, trimmed) do
          [_, host] -> normalize_host(host)
          _ -> normalize_host(trimmed)
        end
    end
  end

  def parse_endpoint_host(_), do: nil

  @spec verify_endpoint_binding(map(), map()) :: :ok | {:error, term()}
  def verify_endpoint_binding(target_ctx, caps) do
    target_host = normalize_host(Map.get(target_ctx, :host))
    cap_host = parse_endpoint_host(cap_get(caps, :endpoint))
    requested_port = Map.get(target_ctx, :gnmi_port)
    cap_port = cap_get(caps, :port) || parse_endpoint_port(cap_get(caps, :endpoint))

    cond do
      is_binary(target_host) and is_binary(cap_host) and target_host != cap_host ->
        {:error, {:gnmi_endpoint_mismatch, target_host, cap_host}}

      is_integer(requested_port) and is_integer(cap_port) and requested_port != cap_port ->
        {:error, {:gnmi_endpoint_mismatch, requested_port, cap_port}}

      true ->
        :ok
    end
  end

  @spec verify_scope_targets_against_caps(map(), [map()]) :: {:ok, map()} | {:error, term()}
  def verify_scope_targets_against_caps(caps, targets) do
    models = normalize_models(cap_get(caps, :supported_models) || [])
    verified_origin = cap_get(caps, :verified_origin)
    verified_paths = parse_verified_paths(cap_get(caps, :verified_paths) || [])

    Enum.reduce_while(targets, {:ok, caps}, fn %{origin: origin, path: path}, {:ok, _} ->
      cond do
        not matches_origin_models?(models, origin) ->
          {:halt, {:error, {:gnmi_model_not_supported, origin}}}

        not verified_origin_allows?(verified_origin, origin) ->
          {:halt, {:error, {:gnmi_origin_not_verified, origin}}}

        not path_model_supported?(models, origin, path) ->
          {:halt, {:error, {:gnmi_model_not_supported, path}}}

        not verified_paths_cover?(verified_paths, path) ->
          {:halt, {:error, {:gnmi_path_not_verified, path}}}

        true ->
          {:cont, {:ok, caps}}
      end
    end)
  end

  @spec read_verified?(map()) :: boolean()
  def read_verified?(caps) do
    eligibility = cap_get(caps, :config_eligibility)
    cap_get(caps, :read_verified) == true or eligibility in ["read_verified", "write_enabled"]
  end

  @spec write_eligible?(map(), map(), keyword()) :: boolean()
  def write_eligible?(target_ctx, caps, opts \\ []) do
    profile_write = Map.get(target_ctx, :gnmi_write_enabled)

    cap_write =
      cap_get(caps, :write_enabled) == true or
        cap_get(caps, :config_eligibility) == "write_enabled"

    case profile_write do
      false -> false
      true -> true
      nil -> cap_write or matching_write_profile?(Map.get(target_ctx, :device_uid), opts)
    end
  end

  @spec matching_write_profile?(String.t() | nil, keyword()) :: boolean()
  def matching_write_profile?(device_uid, opts \\ [])

  def matching_write_profile?(device_uid, opts) when is_binary(device_uid) and device_uid != "" do
    case Keyword.get(opts, :profile_write_check) do
      fun when is_function(fun, 1) ->
        fun.(device_uid) == true

      nil ->
        if Process.whereis(ServiceRadar.Repo) do
          actor =
            Keyword.get(opts, :capability_actor, SystemActor.system(:ncm_transport_resolver))

          case Profile.list_enabled(actor: actor) do
            {:ok, profiles} ->
              profiles
              |> Enum.filter(&(&1.gnmi_write_enabled == true))
              |> Enum.any?(&device_matches_profile?(device_uid, &1, actor))

            _ ->
              false
          end
        else
          false
        end
    end
  rescue
    _ -> false
  end

  def matching_write_profile?(_, _), do: false

  @spec normalize_models(term()) :: [map()]
  def normalize_models(models) when is_list(models) do
    Enum.map(models, fn m ->
      %{
        "name" => cap_get(m, :name) || "",
        "organization" => cap_get(m, :organization) || "",
        "version" => cap_get(m, :version) || ""
      }
    end)
  end

  def normalize_models(_), do: []

  @spec cap_get(map(), atom()) :: term()
  def cap_get(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  def cap_get(_, _), do: nil

  defp device_matches_profile?(
         device_uid,
         %Profile{target_query: query, vendor_syntax: vendor},
         actor
       )
       when is_binary(query) do
    case TargetResolver.resolve_target_query(query, vendor, actor: actor) do
      {:ok, targets} -> Enum.any?(targets, &(&1.device_uid == device_uid))
      _ -> false
    end
  end

  defp device_matches_profile?(_, _, _), do: false

  defp matches_origin_models?([], _origin), do: false

  defp matches_origin_models?(models, origin) do
    norm = origin |> to_string() |> String.trim() |> String.downcase()

    cond do
      norm == "" ->
        true

      norm == "openconfig" ->
        Enum.any?(models, fn m ->
          name = String.downcase(m["name"] || "")
          org = String.downcase(m["organization"] || "")

          String.starts_with?(name, "openconfig-") or org == "openconfig" or
            String.starts_with?(org, "openconfig ")
        end)

      true ->
        Enum.any?(models, fn m ->
          name = String.downcase(m["name"] || "")
          org = String.downcase(m["organization"] || "")

          name == norm or String.starts_with?(name, norm <> "-") or
            String.starts_with?(name, norm <> "_") or org == norm
        end)
    end
  end

  defp path_model_supported?(models, origin, path) do
    case GnmiPath.parse_path_segments(path || "/") do
      {:ok, []} ->
        true

      {:ok, [%{name: root_seg} | _]} ->
        model_names = MapSet.new(models, &String.downcase(&1["name"] || ""))
        norm_origin = origin |> to_string() |> String.trim() |> String.downcase()

        case String.split(root_seg, ":", parts: 2) do
          [mod, _local] when mod != "" ->
            MapSet.member?(model_names, String.downcase(mod))

          [local] ->
            norm_local = String.downcase(local)

            if norm_origin in ["", "openconfig"] do
              case Map.get(@openconfig_root_models, norm_local) do
                nil -> false
                allowed -> Enum.any?(allowed, &MapSet.member?(model_names, &1))
              end
            else
              MapSet.member?(model_names, norm_local) or
                MapSet.member?(model_names, "#{norm_origin}-#{norm_local}") or
                MapSet.member?(model_names, "#{norm_origin}_#{norm_local}") or
                Enum.any?(models, fn m ->
                  n = String.downcase(m["name"] || "")

                  String.starts_with?(n, "#{norm_origin}-#{norm_local}") or
                    String.ends_with?(n, "-#{norm_local}")
                end)
            end
        end

      _ ->
        false
    end
  end

  defp verified_origin_allows?(v, o) when is_binary(v) and is_binary(o),
    do: String.downcase(v) == String.downcase(o)

  defp verified_origin_allows?(_, _), do: false

  defp parse_verified_paths(paths) when is_list(paths) do
    Enum.flat_map(paths, fn p ->
      case GnmiPath.parse_path_segments(p) do
        {:ok, segs} -> [segs]
        _ -> []
      end
    end)
  end

  defp parse_verified_paths(_), do: []
  defp verified_paths_cover?([], _path), do: false

  defp verified_paths_cover?(verified_segs_list, path) do
    case GnmiPath.parse_path_segments(path || "/") do
      {:ok, target_segs} ->
        Enum.any?(verified_segs_list, &GnmiPath.segments_prefix_match?(&1, target_segs))

      _ ->
        false
    end
  end

  defp normalize_host(h) when is_binary(h) do
    trimmed =
      h
      |> String.trim()
      |> String.trim_leading("[")
      |> String.trim_trailing("]")
      |> String.downcase()

    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_host(_), do: nil
end
