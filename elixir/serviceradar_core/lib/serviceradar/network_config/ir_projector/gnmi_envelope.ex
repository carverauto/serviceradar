defmodule ServiceRadar.NetworkConfig.IrProjector.GnmiEnvelope do
  @moduledoc """
  OpenConfig / gNMI snapshot envelope (`serviceradar.gnmi_config_snapshot.v1`)
  detection and JSON_IETF tree reconstruction for `IrProjector`.
  """

  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.GnmiRollback.Reconstruct
  alias ServiceRadar.NetworkConfig.Revision

  @gnmi_snapshot_schema "serviceradar.gnmi_config_snapshot.v1"
  @openconfig_root_modules %{
    "system" => "openconfig-system:system",
    "interfaces" => "openconfig-interfaces:interfaces"
  }

  @spec openconfig_gnmi_revision?(Revision.t()) :: boolean()
  def openconfig_gnmi_revision?(%Revision{} = revision) do
    vendor =
      if is_binary(revision.vendor_syntax),
        do: revision.vendor_syntax |> String.trim() |> String.downcase(),
        else: ""

    cond do
      vendor in ["openconfig", "openconfig_gnmi"] -> true
      revision.config_format not in ["yang_json_ietf", "yang_json"] -> false
      true -> openconfig_body_or_metadata?(revision)
    end
  end

  @spec prepare_openconfig_json_body(String.t()) :: {:ok, String.t()} | {:error, term()}
  def prepare_openconfig_json_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"schema" => @gnmi_snapshot_schema, "updates" => updates} = env}
      when is_list(updates) ->
        reconstruct_gnmi_envelope(env, updates)

      _ ->
        {:ok, body}
    end
  end

  @spec envelope_requested_paths(String.t() | nil) :: [String.t()]
  def envelope_requested_paths(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"schema" => @gnmi_snapshot_schema, "requested_paths" => reqs}} when is_list(reqs) ->
        Enum.flat_map(reqs, fn
          %{"path" => p} = item when is_binary(p) and p != "" ->
            origin = Map.get(item, "origin")
            if origin in [nil, "", "openconfig"], do: [p], else: []

          _ ->
            []
        end)

      _ ->
        []
    end
  end

  def envelope_requested_paths(_), do: []

  defp openconfig_body_or_metadata?(%Revision{} = rev) do
    case Jason.decode(rev.body || "") do
      {:ok, %{"schema" => @gnmi_snapshot_schema, "updates" => updates} = env}
      when is_list(updates) ->
        envelope_has_openconfig?(env, updates, rev)

      {:ok, doc} when is_map(doc) ->
        Enum.any?(Map.keys(doc), &String.starts_with?(&1, "openconfig-")) or
          scopes_or_models_openconfig?(rev)

      _ ->
        scopes_or_models_openconfig?(rev)
    end
  end

  defp envelope_has_openconfig?(env, updates, rev) do
    req_paths = parse_requested_paths(Map.get(env, "requested_paths") || [])

    update_origins =
      Enum.flat_map(updates, fn
        upd when is_map(upd) ->
          raw_origin = Map.get(upd, "origin") || ""
          prefix = Map.get(upd, "prefix") || ""
          rel = Map.get(upd, "path") || "/"

          with {:ok, full_path} <- GnmiPath.join_paths(prefix, rel),
               {:ok, segs} <- GnmiPath.parse_path_segments(full_path),
               {:ok, resolved} <- resolve_envelope_origin(raw_origin, segs, req_paths) do
            [{resolved, segs, Map.get(upd, "val_json_ietf") || Map.get(upd, "val_json")}]
          else
            _ -> []
          end

        _ ->
          []
      end)

    explicit_oc? =
      Enum.any?(update_origins, fn {o, _, _} -> o == "openconfig" end) or
        Enum.any?(req_paths, fn %{origin: o} -> o == "openconfig" end)

    empty_origin_oc? =
      Enum.any?(update_origins, fn
        {"", segs, raw_val} -> path_or_val_openconfig?(segs, raw_val)
        _ -> false
      end)

    explicit_oc? or empty_origin_oc? or
      (update_origins == [] and req_paths == [] and scopes_or_models_openconfig?(rev))
  end

  defp path_or_val_openconfig?(segs, raw_val) do
    seg_oc? =
      case segs do
        [%{name: name} | _] -> String.starts_with?(name, "openconfig-")
        _ -> false
      end

    val_oc? =
      if is_binary(raw_val) do
        case Jason.decode(raw_val) do
          {:ok, m} when is_map(m) ->
            Enum.any?(Map.keys(m), &String.starts_with?(&1, "openconfig-"))

          _ ->
            false
        end
      else
        false
      end

    seg_oc? or val_oc?
  end

  defp scopes_or_models_openconfig?(%Revision{} = rev) do
    scope_oc? =
      Enum.any?(rev.scope_paths || [], fn
        %{"origin" => "openconfig"} -> true
        %{origin: "openconfig"} -> true
        %{"path" => p} when is_binary(p) -> String.starts_with?(p, "/openconfig-")
        _ -> false
      end)

    model_oc? =
      Enum.any?(rev.yang_models || [], fn
        %{"name" => name} when is_binary(name) -> String.starts_with?(name, "openconfig-")
        %{name: name} when is_binary(name) -> String.starts_with?(name, "openconfig-")
        name when is_binary(name) -> String.starts_with?(name, "openconfig-")
        _ -> false
      end)

    scope_oc? or model_oc?
  end

  defp reconstruct_gnmi_envelope(env, updates) do
    req_paths = parse_requested_paths(Map.get(env, "requested_paths") || [])

    updates
    |> Enum.reduce_while({:ok, %{}}, fn upd, {:ok, acc} ->
      apply_envelope_update(upd, req_paths, acc)
    end)
    |> case do
      {:ok, reconstructed} -> {:ok, Jason.encode!(reconstructed)}
      {:error, _} = err -> err
    end
  end

  defp apply_envelope_update(upd, req_paths, acc) when is_map(upd) do
    raw_origin = Map.get(upd, "origin") || ""
    prefix = Map.get(upd, "prefix") || ""
    rel = Map.get(upd, "path") || "/"
    raw_val = Map.get(upd, "val_json_ietf") || Map.get(upd, "val_json")

    with true <- is_binary(raw_val),
         {:ok, full_path} <- GnmiPath.join_paths(prefix, rel),
         {:ok, segs} <- GnmiPath.parse_path_segments(full_path),
         {:ok, origin} <- resolve_envelope_origin(raw_origin, segs, req_paths),
         {:ok, decoded} <- Jason.decode(raw_val),
         {:ok, next} <- insert_envelope_value(acc, origin, segs, decoded) do
      {:cont, {:ok, next}}
    else
      {:error, reason} -> {:halt, {:error, {:invalid_gnmi_snapshot_envelope, reason}}}
      _ -> {:halt, {:error, {:invalid_gnmi_snapshot_envelope, :malformed_update}}}
    end
  end

  defp apply_envelope_update(_upd, _req_paths, _acc),
    do: {:halt, {:error, {:invalid_gnmi_snapshot_envelope, :malformed_update}}}

  defp insert_envelope_value(acc, origin, segs, decoded) when origin in ["openconfig", ""] do
    case segs do
      [] when is_map(decoded) ->
        Reconstruct.merge_values(acc, normalize_openconfig_root_map(decoded))

      [] ->
        {:error, :non_object_root_update}

      [%{name: first_name} = first | rest] ->
        norm_first = %{first | name: Map.get(@openconfig_root_modules, first_name, first_name)}
        Reconstruct.insert_segments(acc, [norm_first | rest], decoded)
    end
  end

  defp insert_envelope_value(acc, origin, segs, decoded) do
    origin_seg = %{name: "origin:#{origin}", keys: []}
    Reconstruct.insert_segments(acc, [origin_seg | segs], decoded)
  end

  defp normalize_openconfig_root_map(map) do
    Enum.reduce(map, %{}, fn {k, v}, acc ->
      Map.put(acc, Map.get(@openconfig_root_modules, k, k), v)
    end)
  end

  defp parse_requested_paths(list) when is_list(list) do
    Enum.flat_map(list, fn
      item when is_map(item) ->
        origin = Map.get(item, "origin") || ""
        path = Map.get(item, "path") || ""

        case GnmiPath.parse_path_segments(path) do
          {:ok, segs} -> [%{origin: origin, segs: segs}]
          _ -> []
        end

      _ ->
        []
    end)
  end

  defp parse_requested_paths(_), do: []

  defp resolve_envelope_origin(origin, _segs, _req_paths) when is_binary(origin) and origin != "",
    do: {:ok, origin}

  defp resolve_envelope_origin("", segs, req_paths) do
    matching =
      req_paths
      |> Enum.filter(fn %{segs: r_segs} ->
        GnmiPath.segments_prefix_match?(r_segs, segs) or
          GnmiPath.segments_prefix_match?(segs, r_segs)
      end)
      |> Enum.map(& &1.origin)
      |> Enum.uniq()

    case matching do
      [single] ->
        {:ok, single}

      [] ->
        case req_paths |> Enum.map(& &1.origin) |> Enum.uniq() do
          [single] -> {:ok, single}
          [] -> {:ok, ""}
          _ -> {:error, :ambiguous_origin}
        end

      _ ->
        {:error, :ambiguous_origin}
    end
  end
end
