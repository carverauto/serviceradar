defmodule ServiceRadar.NetworkConfig.GnmiRollback do
  @moduledoc """
  Origin-aware atomic rollback operation derivation from versioned
  `serviceradar.gnmi_config_snapshot.v1` envelopes.
  """

  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.GnmiRollback.ExactJson
  alias ServiceRadar.NetworkConfig.GnmiRollback.Reconstruct

  @snapshot_schema "serviceradar.gnmi_config_snapshot.v1"

  @spec derive_rollback_operations(String.t(), [map() | String.t()], String.t()) ::
          {:ok, [map()]} | {:error, term()}
  def derive_rollback_operations(pre_body, rollback_targets, default_origin \\ "openconfig")
      when is_binary(pre_body) and is_list(rollback_targets) do
    with {:ok, targets} <- normalize_rollback_targets(rollback_targets, default_origin),
         {:ok, root} <- Jason.decode(pre_body) do
      case root do
        %{"schema" => @snapshot_schema, "updates" => updates} when is_list(updates) ->
          derive_from_snapshot(root, targets)

        _ ->
          {:error, :unresolvable_pre_backup_snapshot}
      end
    end
  end

  defp derive_from_snapshot(snapshot, targets) do
    req_paths = normalize_snapshot_requested_paths(Map.get(snapshot, "requested_paths") || [])
    updates = Map.get(snapshot, "updates") || []

    with {:ok, parsed_updates} <- parse_snapshot_updates(updates, req_paths) do
      targets
      |> Enum.reduce_while({:ok, []}, fn %{origin: origin, path: path}, {:ok, acc} ->
        case resolve_snapshot_target(origin, path, req_paths, parsed_updates) do
          {:ok, {:found, val}} ->
            {:cont, {:ok, [replace_op(origin, path, val) | acc]}}

          {:ok, :absent} ->
            {:cont, {:ok, [delete_op(origin, path) | acc]}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        {:error, _} = err -> err
      end
    end
  end

  defp replace_op(origin, path, val) do
    %{
      "op" => "replace",
      "origin" => origin,
      "path" => path,
      "encoding" => "json_ietf",
      "value_json" => val
    }
  end

  defp delete_op(origin, path) do
    %{"op" => "delete", "origin" => origin, "path" => path, "encoding" => "json_ietf"}
  end

  defp parse_snapshot_updates(updates, req_paths) do
    updates
    |> Enum.reduce_while({:ok, []}, fn upd, {:ok, acc} ->
      raw_origin = Map.get(upd, "origin") || ""
      prefix = Map.get(upd, "prefix") || ""
      rel = Map.get(upd, "path") || "/"
      raw_val = Map.get(upd, "val_json_ietf") || Map.get(upd, "val_json")

      with true <- is_binary(raw_val),
           {:ok, full_path} <- GnmiPath.join_paths(prefix, rel),
           {:ok, segs} <- GnmiPath.parse_path_segments(full_path),
           {:ok, origin} <- resolve_update_origin(raw_origin, segs, req_paths),
           {:ok, decoded} <- ExactJson.decode(raw_val) do
        {:cont, {:ok, [%{origin: origin, path: full_path, segs: segs, value: decoded} | acc]}}
      else
        {:error, :ambiguous_pre_backup_snapshot} ->
          {:halt, {:error, :ambiguous_pre_backup_snapshot}}

        _ ->
          {:halt, {:error, :malformed_pre_backup_snapshot}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp resolve_update_origin(origin, _segs, _req_paths) when is_binary(origin) and origin != "",
    do: {:ok, origin}

  defp resolve_update_origin("", segs, req_paths) do
    matching_origins =
      req_paths
      |> Enum.filter(fn %{segs: r_segs} ->
        GnmiPath.segments_prefix_match?(r_segs, segs) or
          GnmiPath.segments_prefix_match?(segs, r_segs)
      end)
      |> Enum.map(& &1.origin)
      |> Enum.uniq()

    case matching_origins do
      [single] ->
        {:ok, single}

      [] ->
        case req_paths |> Enum.map(& &1.origin) |> Enum.uniq() do
          [single] -> {:ok, single}
          [] -> {:ok, ""}
          _ -> {:error, :ambiguous_pre_backup_snapshot}
        end

      _ ->
        {:error, :ambiguous_pre_backup_snapshot}
    end
  end

  defp resolve_snapshot_target(origin, path, req_paths, updates) do
    with {:ok, target_segs} <- GnmiPath.parse_path_segments(path),
         {:ok, base} <- find_ancestor_value(origin, target_segs, updates, path),
         {:ok, merged} <- apply_descendant_updates(base, origin, target_segs, updates, path) do
      case merged do
        {:found, nil} -> {:ok, :absent}
        {:found, value} -> {:ok, {:found, value}}
        :none -> check_confirmed_absence(origin, target_segs, req_paths, updates, path)
      end
    end
  end

  defp find_ancestor_value(origin, target_segs, updates, path) do
    matches =
      Enum.flat_map(updates, fn upd ->
        if origins_match?(upd.origin, origin) do
          case lookup_ancestor_update(upd.segs, upd.value, target_segs) do
            {:ok, val} -> [val]
            :error -> []
          end
        else
          []
        end
      end)

    Enum.reduce_while(matches, {:ok, :none}, fn val, {:ok, acc} ->
      case acc do
        :none ->
          {:cont, {:ok, {:found, val}}}

        {:found, existing} ->
          case Reconstruct.merge_values(existing, val) do
            {:ok, next} -> {:cont, {:ok, {:found, next}}}
            {:error, :conflict} -> {:halt, {:error, {:ambiguous_pre_backup_snapshot, path}}}
          end
      end
    end)
  end

  defp lookup_ancestor_update([], upd_val, target_segs),
    do: GnmiPath.lookup_segments(upd_val, target_segs)

  defp lookup_ancestor_update(upd_segs, upd_val, target_segs)
       when length(target_segs) >= length(upd_segs) do
    prefix_len = length(upd_segs) - 1
    u_last = Enum.at(upd_segs, prefix_len)
    t_last = Enum.at(target_segs, prefix_len)
    rem_segs = Enum.drop(target_segs, length(upd_segs))

    cond do
      not GnmiPath.exact_segments_match?(
        Enum.take(upd_segs, prefix_len),
        Enum.take(target_segs, prefix_len)
      ) ->
        :error

      not GnmiPath.segment_name_matches?(u_last.name, t_last.name) ->
        :error

      GnmiPath.exact_keys_match?(u_last.keys, t_last.keys) ->
        GnmiPath.lookup_segments(upd_val, rem_segs)

      u_last.keys == [] and t_last.keys != [] ->
        with {:ok, item} <- GnmiPath.lookup_list_elem(upd_val, t_last.keys) do
          GnmiPath.lookup_segments(item, rem_segs)
        end

      true ->
        :error
    end
  end

  defp lookup_ancestor_update(_, _, _), do: :error

  defp apply_descendant_updates(base, origin, target_segs, updates, path) do
    target_len = length(target_segs)
    ends_unkeyed? = target_len > 0 and List.last(target_segs).keys == []

    list_updates =
      if ends_unkeyed? do
        Enum.filter(updates, fn upd ->
          origins_match?(upd.origin, origin) and
            length(upd.segs) >= target_len and
            GnmiPath.segments_prefix_match?(target_segs, upd.segs) and
            Enum.at(upd.segs, target_len - 1).keys != []
        end)
      else
        []
      end

    descendants =
      Enum.filter(updates, fn upd ->
        origins_match?(upd.origin, origin) and
          length(upd.segs) > target_len and
          GnmiPath.segments_prefix_match?(target_segs, upd.segs) and
          not (ends_unkeyed? and Enum.at(upd.segs, target_len - 1).keys != [])
      end)

    with {:ok, after_lists} <- apply_list_updates(base, list_updates, target_len, path) do
      apply_strict_descendants(after_lists, descendants, target_len, path)
    end
  end

  defp apply_list_updates(acc, [], _target_len, _path), do: {:ok, acc}

  defp apply_list_updates(acc, list_updates, target_len, path) do
    case acc do
      :none ->
        reconstruct_list_items([], list_updates, target_len, path)

      {:found, list} when is_list(list) ->
        reconstruct_list_items(list, list_updates, target_len, path)

      _ ->
        {:error, {:ambiguous_pre_backup_snapshot, path}}
    end
  end

  defp apply_strict_descendants(acc, [], _target_len, _path), do: {:ok, acc}

  defp apply_strict_descendants(acc, descendants, target_len, path) do
    case acc do
      :none ->
        fold_descendants(%{}, descendants, target_len, path)

      {:found, map} when is_map(map) and not is_struct(map) ->
        fold_descendants(map, descendants, target_len, path)

      _ ->
        {:error, {:ambiguous_pre_backup_snapshot, path}}
    end
  end

  defp fold_descendants(init_map, descendants, target_len, path) do
    descendants
    |> Enum.sort_by(& &1.path)
    |> Enum.reduce_while({:ok, init_map}, fn upd, {:ok, acc} ->
      rel_segs = Enum.drop(upd.segs, target_len)

      case Reconstruct.insert_segments(acc, rel_segs, upd.value) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, :conflict} -> {:halt, {:error, {:ambiguous_pre_backup_snapshot, path}}}
      end
    end)
    |> case do
      {:ok, map} -> {:ok, {:found, map}}
      err -> err
    end
  end

  defp reconstruct_list_items(init_list, list_updates, target_len, path) do
    list_updates
    |> Enum.sort_by(& &1.path)
    |> Enum.reduce_while({:ok, init_list}, fn upd, {:ok, acc} ->
      keys = Enum.at(upd.segs, target_len - 1).keys
      rel_segs = Enum.drop(upd.segs, target_len)

      case Reconstruct.upsert_list_item(acc, keys, rel_segs, upd.value) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, :conflict} -> {:halt, {:error, {:ambiguous_pre_backup_snapshot, path}}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, {:found, list}}
      err -> err
    end
  end

  defp check_confirmed_absence(origin, target_segs, req_paths, updates, path) do
    other_origin_overlap? =
      Enum.any?(updates, fn upd ->
        not origins_match?(upd.origin, origin) and
          (GnmiPath.segments_prefix_match?(upd.segs, target_segs) or
             GnmiPath.segments_prefix_match?(target_segs, upd.segs))
      end)

    origin_has_evidence? = Enum.any?(updates, &origins_match?(&1.origin, origin))

    cond do
      other_origin_overlap? ->
        {:error, {:ambiguous_pre_backup_snapshot, path}}

      updates == [] or not origin_has_evidence? ->
        {:error, {:incomplete_pre_backup_snapshot, path}}

      length(target_segs) <= 1 ->
        {:error, {:incomplete_pre_backup_snapshot, path}}

      snapshot_covers_target?(origin, target_segs, req_paths) ->
        {:ok, :absent}

      true ->
        {:error, {:incomplete_pre_backup_snapshot, path}}
    end
  end

  defp snapshot_covers_target?(origin, target_segs, req_paths) do
    Enum.any?(req_paths, fn %{origin: req_origin, segs: req_segs} ->
      origins_match?(req_origin, origin) and
        GnmiPath.segments_prefix_match?(req_segs, target_segs)
    end)
  end

  defp normalize_snapshot_requested_paths(list) when is_list(list) do
    Enum.flat_map(list, fn item ->
      origin = Map.get(item, "origin") || ""
      path = Map.get(item, "path") || ""

      case GnmiPath.parse_path_segments(path) do
        {:ok, segs} -> [%{origin: origin, segs: segs}]
        _ -> []
      end
    end)
  end

  defp normalize_rollback_targets([], _default_origin), do: {:error, :empty_rollback_targets}

  defp normalize_rollback_targets(targets, default_origin) do
    resolved_default = GnmiPath.resolve_origin(default_origin, "openconfig")

    targets
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      {origin, raw_path} =
        case item do
          %{"path" => p} = m -> {GnmiPath.fetch_origin(m, "origin", resolved_default), p}
          %{path: p} = m -> {GnmiPath.fetch_origin(m, :origin, resolved_default), p}
          p when is_binary(p) -> {resolved_default, p}
          _ -> {nil, nil}
        end

      with true <- is_binary(raw_path),
           :ok <- GnmiPath.validate_origin(origin),
           {:ok, canonical} <- GnmiPath.canonical_path(raw_path) do
        {:cont, {:ok, [%{origin: origin, path: canonical} | acc]}}
      else
        _ -> {:halt, {:error, :invalid_rollback_target}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq()}
      {:error, _} = err -> err
    end
  end

  defp origins_match?(a, b), do: (a || "") == (b || "")
end
