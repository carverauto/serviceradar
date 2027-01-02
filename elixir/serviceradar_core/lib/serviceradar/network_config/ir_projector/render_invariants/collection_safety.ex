defmodule ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.CollectionSafety do
  @moduledoc """
  `R96`/`R97` collection safety checks: rejects unsupported list/section
  removals, firewall rule reorderings, and invalid ACL/prefix-list entry
  sequence orderings.
  """

  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.Structure

  @spec check_firewall_rule_order(map(), map()) ::
          :ok | {:error, {:unsupported_rule_reorder, String.t()}}
  def check_firewall_rule_order(desired_ir, observed_ir) when map_size(observed_ir) > 0 do
    des_fps = Map.get(desired_ir, "firewall_policies")
    obs_by_name = Structure.index_by_name(Map.get(observed_ir, "firewall_policies"))

    if is_list(des_fps) do
      Enum.reduce_while(des_fps, :ok, fn
        %{"name" => name} = des_fp, :ok ->
          obs_fp = Map.get(obs_by_name, name)

          if is_map(obs_fp) and rules_reordered?(des_fp, obs_fp),
            do: {:halt, {:error, {:unsupported_rule_reorder, name}}},
            else: {:cont, :ok}

        _, :ok ->
          {:cont, :ok}
      end)
    else
      :ok
    end
  end

  def check_firewall_rule_order(_desired_ir, _observed_ir), do: :ok

  @spec check_unsupported_list_removals(map(), map()) ::
          :ok | {:error, {:unsupported_list_removal, String.t()}}
  def check_unsupported_list_removals(desired_ir, observed_ir) when map_size(observed_ir) > 0 do
    checks = [
      fn -> check_named_list_removal("interfaces", desired_ir, observed_ir) end,
      fn -> check_iface_ipv4_removals(desired_ir, observed_ir) end,
      fn -> check_named_list_removal("acls", desired_ir, observed_ir) end,
      fn -> check_entry_list_removals("acls", "entries", desired_ir, observed_ir) end,
      fn -> check_named_list_removal("prefix_lists", desired_ir, observed_ir) end,
      fn -> check_entry_list_removals("prefix_lists", "entries", desired_ir, observed_ir) end,
      fn -> check_named_list_removal("firewall_policies", desired_ir, observed_ir) end,
      fn -> check_fw_rule_removals(desired_ir, observed_ir) end,
      fn -> check_ntp_removals(desired_ir, observed_ir) end
    ]

    Enum.reduce_while(checks, :ok, fn check, :ok ->
      case check.() do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  def check_unsupported_list_removals(_desired_ir, _observed_ir), do: :ok

  @spec check_entry_sequence_order(map(), map()) ::
          :ok | {:error, {:unsupported_entry_order, String.t()}}
  def check_entry_sequence_order(desired_ir, observed_ir) do
    with :ok <- check_collection_entry_order("acls", desired_ir, observed_ir) do
      check_collection_entry_order("prefix_lists", desired_ir, observed_ir)
    end
  end

  defp rules_reordered?(des_fp, obs_fp) do
    obs_names =
      obs_fp
      |> Map.get("rules", [])
      |> Enum.map(&Map.get(&1, "name"))
      |> Enum.filter(&is_binary/1)

    des_names =
      des_fp
      |> Map.get("rules", [])
      |> Enum.map(&Map.get(&1, "name"))
      |> Enum.filter(&is_binary/1)

    des_set = MapSet.new(des_names)
    shared_obs = Enum.filter(obs_names, &MapSet.member?(des_set, &1))
    dup_des? = length(des_names) != MapSet.size(des_set)
    dup_des? or Enum.take(des_names, length(shared_obs)) != shared_obs
  end

  defp check_named_list_removal(key, desired_ir, observed_ir) do
    with true <- Map.has_key?(desired_ir, key),
         des_list when is_list(des_list) <- Map.get(desired_ir, key),
         obs_list when is_list(obs_list) <- Map.get(observed_ir, key) do
      des_names = MapSet.new(des_list, &Map.get(&1, "name"))
      removed? = Enum.any?(obs_list, &(not MapSet.member?(des_names, Map.get(&1, "name"))))
      if removed?, do: {:error, {:unsupported_list_removal, key}}, else: :ok
    else
      _ -> :ok
    end
  end

  defp check_iface_ipv4_removals(desired_ir, observed_ir) do
    obs_by_name = Structure.index_by_name(Map.get(observed_ir, "interfaces"))

    desired_ir
    |> Map.get("interfaces")
    |> List.wrap()
    |> Enum.reduce_while(:ok, fn
      %{"name" => name, "ipv4_addresses" => des_ips}, :ok when is_list(des_ips) ->
        obs_ips = obs_by_name |> Map.get(name, %{}) |> Map.get("ipv4_addresses")

        if is_list(obs_ips) and obs_ips -- des_ips != [],
          do: {:halt, {:error, {:unsupported_list_removal, "interfaces.#{name}.ipv4_addresses"}}},
          else: {:cont, :ok}

      _, :ok ->
        {:cont, :ok}
    end)
  end

  defp check_entry_list_removals(top_key, sub_key, desired_ir, observed_ir) do
    obs_by_name = Structure.index_by_name(Map.get(observed_ir, top_key))

    desired_ir
    |> Map.get(top_key)
    |> List.wrap()
    |> Enum.reduce_while(:ok, fn
      %{"name" => name} = des_obj, :ok ->
        with true <- Map.has_key?(des_obj, sub_key),
             des_items when is_list(des_items) <- Map.get(des_obj, sub_key),
             %{} = obs_obj <- Map.get(obs_by_name, name),
             obs_items when is_list(obs_items) <- Map.get(obs_obj, sub_key) do
          if list_shrunk_or_seq_removed?(des_items, obs_items),
            do: {:halt, {:error, {:unsupported_list_removal, "#{top_key}.#{name}.#{sub_key}"}}},
            else: {:cont, :ok}
        else
          _ -> {:cont, :ok}
        end

      _, :ok ->
        {:cont, :ok}
    end)
  end

  defp list_shrunk_or_seq_removed?(des_items, obs_items) do
    des_seqs =
      des_items |> Enum.map(&Map.get(&1, "seq")) |> Enum.filter(&is_integer/1) |> MapSet.new()

    obs_seq_removed? =
      Enum.any?(obs_items, fn
        %{"seq" => seq} when is_integer(seq) -> not MapSet.member?(des_seqs, seq)
        _ -> false
      end)

    length(des_items) < length(obs_items) or obs_seq_removed?
  end

  defp check_fw_rule_removals(desired_ir, observed_ir) do
    obs_by_name = Structure.index_by_name(Map.get(observed_ir, "firewall_policies"))

    desired_ir
    |> Map.get("firewall_policies")
    |> List.wrap()
    |> Enum.reduce_while(:ok, fn
      %{"name" => name, "rules" => des_rules}, :ok when is_list(des_rules) ->
        obs_rules = obs_by_name |> Map.get(name, %{}) |> Map.get("rules")

        if is_list(obs_rules) and fw_rules_or_lists_removed?(des_rules, obs_rules),
          do: {:halt, {:error, {:unsupported_list_removal, "firewall_policies.#{name}.rules"}}},
          else: {:cont, :ok}

      _, :ok ->
        {:cont, :ok}
    end)
  end

  defp fw_rules_or_lists_removed?(des_rules, obs_rules) do
    des_by_name = Structure.index_by_name(des_rules)
    rule_removed? = Enum.any?(obs_rules, &(not Map.has_key?(des_by_name, Map.get(&1, "name"))))

    list_emptied? =
      Enum.any?(obs_rules, fn obs_r ->
        case Map.get(des_by_name, Map.get(obs_r, "name")) do
          %{} = des_r ->
            Enum.any?(~w(src_zones dst_zones src_addrs dst_addrs services), fn k ->
              is_list(Map.get(obs_r, k)) and Map.get(obs_r, k) != [] and Map.get(des_r, k) == []
            end)

          nil ->
            false
        end
      end)

    rule_removed? or list_emptied?
  end

  defp check_ntp_removals(desired_ir, observed_ir) do
    des_srvs = get_in(desired_ir, ["services", "ntp", "servers"])
    obs_srvs = get_in(observed_ir, ["services", "ntp", "servers"])

    if is_list(des_srvs) and is_list(obs_srvs) and obs_srvs -- des_srvs != [],
      do: {:error, {:unsupported_list_removal, "services.ntp.servers"}},
      else: :ok
  end

  defp check_collection_entry_order(top_key, desired_ir, observed_ir) do
    obs_by_name = Structure.index_by_name(Map.get(observed_ir, top_key))

    desired_ir
    |> Map.get(top_key, [])
    |> Enum.reduce_while(:ok, fn
      %{"name" => name, "entries" => des_entries}, :ok when is_list(des_entries) ->
        obs_entries =
          case Map.get(obs_by_name, name) do
            %{"entries" => entries} when is_list(entries) -> entries
            _ -> []
          end

        if invalid_entry_order?(des_entries, obs_entries),
          do: {:halt, {:error, {:unsupported_entry_order, "#{top_key}.#{name}.entries"}}},
          else: {:cont, :ok}

      _, :ok ->
        {:cont, :ok}
    end)
  end

  defp invalid_entry_order?(des_entries, obs_entries) do
    indexed_seqs =
      des_entries
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {%{"seq" => seq}, idx} when is_integer(seq) -> [{idx, seq}]
        _ -> []
      end)

    non_ascending? =
      indexed_seqs
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.any?(fn [{_, prev}, {_, cur}] -> cur <= prev end)

    unseq_before_seq? =
      case List.last(indexed_seqs) do
        nil ->
          false

        {last_seq_idx, _} ->
          des_entries
          |> Enum.with_index()
          |> Enum.any?(fn {entry, idx} ->
            idx < last_seq_idx and Map.get(entry, "action") != "remark" and
              not is_integer(Map.get(entry, "seq"))
          end)
      end

    obs_unsequenced? =
      obs_entries != [] and Enum.all?(obs_entries, &(not is_integer(Map.get(&1, "seq"))))

    unseq_prefix_changed? =
      obs_unsequenced? and length(des_entries) >= length(obs_entries) and
        Enum.map(Enum.take(des_entries, length(obs_entries)), &Structure.strip_line_spans/1) !=
          Enum.map(obs_entries, &Structure.strip_line_spans/1)

    non_ascending? or unseq_before_seq? or unseq_prefix_changed?
  end
end
