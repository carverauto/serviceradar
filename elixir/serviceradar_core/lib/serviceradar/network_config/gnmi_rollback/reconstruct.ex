defmodule ServiceRadar.NetworkConfig.GnmiRollback.Reconstruct do
  @moduledoc """
  Conflict-aware YANG JSON subtree merging and keyed list reconstruction for
  `ServiceRadar.NetworkConfig.GnmiRollback`.
  """

  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.GnmiRollback.ExactJson.Decimal

  @numeric_list_keys MapSet.new(~w(index vlan-id sequence-id))

  defguardp is_json_object(term) when is_map(term) and not is_struct(term)

  @spec upsert_list_item([map()], [{String.t(), String.t()}], [map()], term()) ::
          {:ok, [map()]} | {:error, :conflict}
  def upsert_list_item(list, keys, rel_segs, val) do
    case Enum.find_index(list, &list_item_matches?(&1, keys)) do
      nil ->
        seed = Map.new(keys, fn {k, v} -> {k, seed_key_value(k, v)} end)

        with {:ok, item} <- merge_or_insert(seed, keys, rel_segs, val) do
          {:ok, list ++ [item]}
        end

      idx ->
        with {:ok, item} <- merge_or_insert(Enum.at(list, idx), keys, rel_segs, val) do
          {:ok, List.replace_at(list, idx, item)}
        end
    end
  end

  @spec insert_segments(term(), [map()], term()) :: {:ok, term()} | {:error, :conflict}
  def insert_segments(_node, [], val), do: {:ok, val}

  def insert_segments(node, [%{name: name, keys: []} | rest], val) when is_json_object(node) do
    target_key =
      case GnmiPath.matching_map_key(node, name) do
        {:ok, k} -> k
        :error -> name
      end

    case rest do
      [] ->
        case Map.fetch(node, target_key) do
          :error -> {:ok, Map.put(node, target_key, val)}
          {:ok, existing} -> merge_map_entry(node, target_key, existing, val)
        end

      _ ->
        child = Map.get(node, target_key, %{})

        if is_json_object(child) do
          with {:ok, updated} <- insert_segments(child, rest, val) do
            {:ok, Map.put(node, target_key, updated)}
          end
        else
          {:error, :conflict}
        end
    end
  end

  def insert_segments(node, [%{name: name, keys: keys} | rest], val) when is_json_object(node) do
    target_key =
      case GnmiPath.matching_map_key(node, name) do
        {:ok, k} -> k
        :error -> name
      end

    list = Map.get(node, target_key, [])

    if is_list(list) do
      with {:ok, updated_list} <- upsert_list_item(list, keys, rest, val) do
        {:ok, Map.put(node, target_key, updated_list)}
      end
    else
      {:error, :conflict}
    end
  end

  def insert_segments(_, _, _), do: {:error, :conflict}

  @spec merge_values(term(), term()) :: {:ok, term()} | {:error, :conflict}
  def merge_values(a, b) when is_json_object(a) and is_json_object(b) do
    Enum.reduce_while(b, {:ok, a}, fn {k, v}, {:ok, acc} ->
      case GnmiPath.matching_map_key(acc, k) do
        {:ok, existing_key} ->
          cont_or_halt(merge_map_entry(acc, existing_key, Map.fetch!(acc, existing_key), v))

        :error ->
          {:cont, {:ok, Map.put(acc, k, v)}}
      end
    end)
  end

  def merge_values(a, a), do: {:ok, a}
  def merge_values(_, _), do: {:error, :conflict}

  defp merge_or_insert(item, keys, [], val) when is_json_object(item) and is_json_object(val) do
    Enum.reduce_while(val, {:ok, item}, fn {k, v}, {:ok, acc} ->
      selector = find_selector_key(keys, k)

      case GnmiPath.matching_map_key(acc, k) do
        {:ok, existing_key} ->
          res =
            case selector do
              {kn, kv} -> reconcile_key_leaf(acc, existing_key, kn, kv, v)
              nil -> merge_map_entry(acc, existing_key, Map.fetch!(acc, existing_key), v)
            end

          cont_or_halt(res)

        :error ->
          case selector do
            {kn, kv} -> cont_or_halt(put_verified_key_leaf(acc, k, kn, kv, v))
            nil -> {:cont, {:ok, Map.put(acc, k, v)}}
          end
      end
    end)
  end

  defp merge_or_insert(_item, _keys, [], _val), do: {:error, :conflict}

  defp merge_or_insert(item, keys, [%{name: leaf_name, keys: []}], val)
       when is_json_object(item) do
    case find_selector_key(keys, leaf_name) do
      {kn, kv} ->
        case GnmiPath.matching_map_key(item, leaf_name) do
          {:ok, existing_key} -> reconcile_key_leaf(item, existing_key, kn, kv, val)
          :error -> put_verified_key_leaf(item, leaf_name, kn, kv, val)
        end

      nil ->
        insert_segments(item, [%{name: leaf_name, keys: []}], val)
    end
  end

  defp merge_or_insert(item, _keys, rel_segs, val), do: insert_segments(item, rel_segs, val)

  defp cont_or_halt({:ok, next}), do: {:cont, {:ok, next}}
  defp cont_or_halt(err), do: {:halt, err}

  defp merge_map_entry(parent, key, existing, incoming) do
    with {:ok, merged} <- merge_values(existing, incoming) do
      {:ok, Map.put(parent, key, merged)}
    end
  end

  defp seed_key_value(key_name, raw) when is_binary(raw) do
    local = local_yang_name(key_name)

    if MapSet.member?(@numeric_list_keys, local) and
         Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, raw) do
      String.to_integer(raw)
    else
      raw
    end
  end

  defp find_selector_key(keys, field_name) do
    local = local_yang_name(field_name)
    Enum.find(keys, fn {kn, _} -> local_yang_name(kn) == local end)
  end

  defp reconcile_key_leaf(acc, existing_key, kn, kv, incoming) do
    prev = Map.fetch!(acc, existing_key)

    with {:ok, got} <- scalar_key_str(incoming),
         true <- GnmiPath.key_value_matches?(kn, got, kv) do
      cond do
        prev === incoming -> {:ok, acc}
        prev === seed_key_value(kn, kv) -> {:ok, Map.put(acc, existing_key, incoming)}
        true -> {:error, :conflict}
      end
    else
      _ -> {:error, :conflict}
    end
  end

  defp put_verified_key_leaf(acc, key, kn, kv, incoming) do
    with {:ok, got} <- scalar_key_str(incoming),
         true <- GnmiPath.key_value_matches?(kn, got, kv) do
      {:ok, Map.put(acc, key, incoming)}
    else
      _ -> {:error, :conflict}
    end
  end

  defp scalar_key_str(%Decimal{raw: raw}), do: {:ok, raw}
  defp scalar_key_str(v) when is_binary(v), do: {:ok, v}
  defp scalar_key_str(v) when is_integer(v), do: {:ok, Integer.to_string(v)}
  defp scalar_key_str(v) when is_boolean(v), do: {:ok, Atom.to_string(v)}
  defp scalar_key_str(_), do: :error

  defp local_yang_name(name) when is_binary(name) do
    case String.split(name, ":", parts: 2) do
      [_, local] when local != "" -> local
      _ -> name
    end
  end

  defp list_item_matches?(item, keys) when is_json_object(item) do
    Enum.all?(keys, fn {k, v} ->
      with {:ok, actual} <- GnmiPath.find_matching_key(item, k),
           {:ok, got} <- scalar_key_str(actual) do
        GnmiPath.key_value_matches?(k, got, v)
      else
        _ -> false
      end
    end)
  end

  defp list_item_matches?(_, _), do: false
end
