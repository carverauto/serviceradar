defmodule ServiceRadar.NetworkConfig.IrProjector.RenderInvariants do
  @moduledoc """
  Structural render-safety invariants enforced by `RenderGuard`:
  - `R95`: rejects partial structured edits to opaque `raw` ACL entries or
    inconsistent `raw` + structured ACL fields.
  - `R96`: rejects unsupported list/section removals when target renderers only
    emit add/update commands.
  - `R97`: rejects firewall rule reorderings when renderers cannot move rules.
  - `R100`: rejects ambiguous multi-VRF `ssh`/`https-server` mutations on Aruba AOS-CX.
  """

  @port_ops MapSet.new(~w(eq gt lt neq range))

  @spec validate(String.t(), map(), map()) :: :ok | {:error, term()}
  def validate(vendor, desired_ir, observed_ir) do
    with :ok <- validate_ir_shapes(desired_ir),
         :ok <- validate_ir_shapes(observed_ir),
         :ok <- check_aruba_vrf_ambiguity(vendor, desired_ir, observed_ir),
         :ok <- check_opaque_acl_edits(desired_ir, observed_ir),
         :ok <- check_firewall_rule_order(desired_ir, observed_ir),
         :ok <- check_unsupported_list_removals(desired_ir, observed_ir),
         :ok <- check_fortios_ntp_edit_ids(vendor, desired_ir, observed_ir),
         :ok <- check_panos_ntp_slots(vendor, desired_ir, observed_ir) do
      check_entry_sequence_order(desired_ir, observed_ir)
    end
  end

  @spec validate_ir_shapes(term()) :: :ok | {:error, term()}
  def validate_ir_shapes(ir) when is_map(ir) do
    with :ok <- validate_services_shape(ir),
         :ok <- validate_interfaces_shape(ir),
         :ok <- validate_entry_collection_shape(ir, "acls"),
         :ok <- validate_entry_collection_shape(ir, "prefix_lists"),
         :ok <- validate_firewall_policies_shape(ir) do
      validate_unmodeled_shape(ir)
    end
  end

  def validate_ir_shapes(_), do: {:error, {:invalid_ir_shape, "$"}}

  defp validate_services_shape(ir) do
    case Map.fetch(ir, "services") do
      :error ->
        :ok

      {:ok, svcs} when is_map(svcs) ->
        Enum.reduce_while(svcs, :ok, fn {k, v}, :ok ->
          key = to_string(k)

          cond do
            not is_map(v) ->
              {:halt, {:error, {:invalid_ir_shape, "services.#{key}"}}}

            key == "ntp" ->
              case validate_optional_string_list(v, "servers", "services.ntp.servers") do
                :ok -> {:cont, :ok}
                err -> {:halt, err}
              end

            true ->
              {:cont, :ok}
          end
        end)

      {:ok, _} ->
        {:error, {:invalid_ir_shape, "services"}}
    end
  end

  defp validate_interfaces_shape(ir) do
    validate_map_list_field(ir, "interfaces", fn iface, path ->
      with :ok <- validate_optional_binary(iface, "name", "#{path}.name") do
        validate_optional_string_list(iface, "ipv4_addresses", "#{path}.ipv4_addresses")
      end
    end)
  end

  defp validate_entry_collection_shape(ir, key) do
    validate_map_list_field(ir, key, fn obj, path ->
      with :ok <- validate_optional_binary(obj, "name", "#{path}.name") do
        validate_map_list_field(
          obj,
          "entries",
          fn entry, epath ->
            case Map.fetch(entry, "seq") do
              :error -> :ok
              {:ok, seq} when is_integer(seq) -> :ok
              {:ok, _} -> {:error, {:invalid_ir_shape, "#{epath}.seq"}}
            end
          end,
          path
        )
      end
    end)
  end

  defp validate_firewall_policies_shape(ir) do
    validate_map_list_field(ir, "firewall_policies", fn fp, path ->
      with :ok <- validate_optional_binary(fp, "name", "#{path}.name") do
        validate_map_list_field(
          fp,
          "rules",
          fn rule, rpath ->
            with :ok <- validate_optional_binary(rule, "name", "#{rpath}.name") do
              Enum.reduce_while(~w(src_zones dst_zones src_addrs dst_addrs services), :ok, fn rk,
                                                                                              :ok ->
                case validate_optional_string_list(rule, rk, "#{rpath}.#{rk}") do
                  :ok -> {:cont, :ok}
                  err -> {:halt, err}
                end
              end)
            end
          end,
          path
        )
      end
    end)
  end

  defp validate_unmodeled_shape(ir) do
    validate_map_list_field(ir, "unmodeled_stanzas", fn _stanza, _path -> :ok end)
  end

  defp validate_map_list_field(map, key, item_validator, prefix \\ nil) do
    field_path = if prefix, do: "#{prefix}.#{key}", else: key

    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, list} when is_list(list) ->
        list
        |> Enum.with_index()
        |> Enum.reduce_while(:ok, fn
          {item, idx}, :ok when is_map(item) ->
            case item_validator.(item, "#{field_path}[#{idx}]") do
              :ok -> {:cont, :ok}
              err -> {:halt, err}
            end

          {_other, idx}, :ok ->
            {:halt, {:error, {:invalid_ir_shape, "#{field_path}[#{idx}]"}}}
        end)

      {:ok, _} ->
        {:error, {:invalid_ir_shape, field_path}}
    end
  end

  defp validate_optional_binary(map, key, path) do
    case Map.fetch(map, key) do
      :error -> :ok
      {:ok, val} when is_binary(val) -> :ok
      {:ok, _} -> {:error, {:invalid_ir_shape, path}}
    end
  end

  defp validate_optional_string_list(map, key, path) do
    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1), do: :ok, else: {:error, {:invalid_ir_shape, path}}

      {:ok, _} ->
        {:error, {:invalid_ir_shape, path}}
    end
  end

  defp check_aruba_vrf_ambiguity("aruba_aoscx", desired_ir, observed_ir)
       when map_size(observed_ir) > 0 do
    des_svcs = Map.get(desired_ir, "services") || %{}
    obs_svcs = Map.get(observed_ir, "services") || %{}
    unmodeled = Map.get(observed_ir, "unmodeled_stanzas") || []

    ambiguous =
      Enum.find(["ssh", "https_server"], fn svc ->
        Map.has_key?(des_svcs, svc) and
          strip_line_spans(Map.get(des_svcs, svc)) != strip_line_spans(Map.get(obs_svcs, svc)) and
          aruba_vrf_conflict?(svc, unmodeled)
      end)

    if ambiguous, do: {:error, {:unsupported_render_paths, ["services.#{ambiguous}"]}}, else: :ok
  end

  defp check_aruba_vrf_ambiguity(_vendor, _desired_ir, _observed_ir), do: :ok

  defp aruba_vrf_conflict?(svc, unmodeled) do
    {bare, prefix} =
      if svc == "ssh",
        do: {"ssh server", "ssh server vrf "},
        else: {"https-server", "https-server vrf "}

    vrfs =
      unmodeled
      |> Enum.flat_map(fn
        %{"raw" => raw} when is_binary(raw) ->
          trimmed = String.trim(raw)

          cond do
            trimmed == bare ->
              ["mgmt"]

            String.starts_with?(trimmed, prefix) ->
              [trimmed |> String.trim_leading(prefix) |> String.trim()]

            true ->
              []
          end

        _ ->
          []
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    length(vrfs) > 1
  end

  defp check_opaque_acl_edits(desired_ir, observed_ir) do
    des_acls = Map.get(desired_ir, "acls")
    obs_by_name = index_by_name(Map.get(observed_ir, "acls"))

    if is_list(des_acls) do
      Enum.reduce_while(des_acls, :ok, fn
        %{"name" => name} = des_acl, :ok ->
          obs_acl = Map.get(obs_by_name, name)
          obs_entries = if is_map(obs_acl), do: Map.get(obs_acl, "entries") || [], else: []
          des_entries = Map.get(des_acl, "entries") || []

          if invalid_acl_entries?(des_entries, obs_entries),
            do: {:halt, {:error, {:opaque_acl_partial_edit, name}}},
            else: {:cont, :ok}

        _, :ok ->
          {:cont, :ok}
      end)
    else
      :ok
    end
  end

  defp invalid_acl_entries?(des_entries, obs_entries) do
    obs_by_seq =
      Enum.reduce(obs_entries, %{}, fn
        %{"seq" => seq} = e, acc when is_integer(seq) -> Map.put_new(acc, seq, e)
        _, acc -> acc
      end)

    des_entries
    |> Enum.with_index()
    |> Enum.any?(fn {des_e, idx} ->
      obs_e =
        case Map.get(des_e, "seq") do
          seq when is_integer(seq) -> Map.get(obs_by_seq, seq)
          _ -> Enum.at(obs_entries, idx)
        end

      opaque_partial_edit?(des_e, obs_e) or inconsistent_raw_and_struct?(des_e)
    end)
  end

  defp opaque_partial_edit?(des_e, obs_e) when is_map(des_e) and is_map(obs_e) do
    opaque_acl_entry?(obs_e) and strip_line_spans(des_e) != strip_line_spans(obs_e)
  end

  defp opaque_partial_edit?(_des_e, _obs_e), do: false

  defp opaque_acl_entry?(%{"raw" => raw} = e) when is_binary(raw) do
    String.trim(raw) != "" and Map.get(e, "action") != "remark" and
      not entry_has_structured_fields?(e)
  end

  defp opaque_acl_entry?(_), do: false

  defp entry_has_structured_fields?(e) when is_map(e) do
    Enum.any?(~w(protocol src dst dst_port), &Map.has_key?(e, &1))
  end

  defp inconsistent_raw_and_struct?(%{"raw" => raw} = e) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed != "" and entry_has_structured_fields?(e) and Map.get(e, "action") != "remark" do
      case parse_acl_raw(trimmed) do
        {:ok, parsed} -> not raw_matches_structured?(parsed, e)
        :opaque -> true
      end
    else
      false
    end
  end

  defp inconsistent_raw_and_struct?(_), do: false

  defp raw_matches_structured?(parsed, e) do
    seq_ok =
      case Map.fetch(e, "seq") do
        {:ok, s} -> Map.get(parsed, "seq") == s
        :error -> not Map.has_key?(parsed, "seq")
      end

    action_ok = Map.get(parsed, "action") == Map.get(e, "action")

    fields_ok =
      Enum.all?(~w(protocol src dst dst_port), fn k ->
        case Map.fetch(e, k) do
          {:ok, v} -> Map.get(parsed, k) == v
          :error -> true
        end
      end)

    seq_ok and action_ok and fields_ok
  end

  defp parse_acl_raw(raw) do
    {seq, act, rest} =
      case String.split(raw) do
        [s, a | tl] when a in ["permit", "deny", "remark", "comment"] ->
          case Integer.parse(s) do
            {n, ""} when n > 0 ->
              {n, normalize_acl_action(a), tl}

            _ ->
              if s in ["permit", "deny", "remark", "comment"],
                do: {nil, normalize_acl_action(s), [a | tl]},
                else: {nil, nil, []}
          end

        [a | tl] when a in ["permit", "deny", "remark", "comment"] ->
          {nil, normalize_acl_action(a), tl}

        _ ->
          {nil, nil, []}
      end

    if is_nil(act), do: :opaque, else: parse_acl_rest(seq, act, rest)
  end

  defp normalize_acl_action("comment"), do: "remark"
  defp normalize_acl_action(act), do: act

  defp parse_acl_rest(seq, act, [src]) do
    base = %{"action" => act, "src" => src}
    {:ok, if(is_integer(seq), do: Map.put(base, "seq", seq), else: base)}
  end

  defp parse_acl_rest(seq, act, ["host", ip]) do
    base = %{"action" => act, "src" => "host #{ip}"}
    {:ok, if(is_integer(seq), do: Map.put(base, "seq", seq), else: base)}
  end

  defp parse_acl_rest(seq, act, [ip, mask]) do
    if String.contains?(mask, ".") do
      base = %{"action" => act, "src" => "#{ip} #{mask}"}
      {:ok, if(is_integer(seq), do: Map.put(base, "seq", seq), else: base)}
    else
      :opaque
    end
  end

  defp parse_acl_rest(seq, act, [proto | rest]) when length(rest) >= 2 do
    with {:ok, src, after_src} <- take_acl_addr(rest),
         {:ok, dst, rem_toks} <- take_acl_addr(after_src),
         {:ok, dst_port} <- parse_acl_port(rem_toks) do
      base = %{"action" => act, "protocol" => proto, "src" => src, "dst" => dst}
      base = if is_integer(seq), do: Map.put(base, "seq", seq), else: base
      base = if dst_port, do: Map.put(base, "dst_port", dst_port), else: base
      {:ok, base}
    else
      _ -> :opaque
    end
  end

  defp parse_acl_rest(_, _, _), do: :opaque

  defp take_acl_addr(["any" | rest]), do: {:ok, "any", rest}
  defp take_acl_addr(["host", ip | rest]), do: {:ok, "host #{ip}", rest}

  defp take_acl_addr([a, b | rest]) do
    cond do
      String.contains?(a, "/") -> {:ok, a, [b | rest]}
      String.contains?(b, ".") and not MapSet.member?(@port_ops, b) -> {:ok, "#{a} #{b}", rest}
      true -> {:ok, a, [b | rest]}
    end
  end

  defp take_acl_addr([a]), do: {:ok, a, []}
  defp take_acl_addr([]), do: :error

  defp parse_acl_port([]), do: {:ok, nil}
  defp parse_acl_port(["eq", port]), do: {:ok, port}
  defp parse_acl_port([op, port]) when op in ["gt", "lt", "neq"], do: {:ok, "#{op} #{port}"}
  defp parse_acl_port(["range", p1, p2]), do: {:ok, "range #{p1} #{p2}"}
  defp parse_acl_port(_), do: :error

  defp check_firewall_rule_order(desired_ir, observed_ir) when map_size(observed_ir) > 0 do
    des_fps = Map.get(desired_ir, "firewall_policies")
    obs_by_name = index_by_name(Map.get(observed_ir, "firewall_policies"))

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

  defp check_firewall_rule_order(_desired_ir, _observed_ir), do: :ok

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

  defp check_unsupported_list_removals(desired_ir, observed_ir) when map_size(observed_ir) > 0 do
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

  defp check_unsupported_list_removals(_desired_ir, _observed_ir), do: :ok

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
    obs_by_name = index_by_name(Map.get(observed_ir, "interfaces"))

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
    obs_by_name = index_by_name(Map.get(observed_ir, top_key))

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
    obs_by_name = index_by_name(Map.get(observed_ir, "firewall_policies"))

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
    des_by_name = index_by_name(des_rules)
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

  defp check_fortios_ntp_edit_ids("fortinet_fortios", desired_ir, observed_ir) do
    case get_in(desired_ir, ["services", "ntp", "servers"]) do
      des_srvs when is_list(des_srvs) ->
        obs_srvs = get_in(observed_ir, ["services", "ntp", "servers"]) || []
        unmodeled = Map.get(observed_ir, "unmodeled_stanzas") || []

        if fortios_ntp_edit_ids_valid?(des_srvs, obs_srvs, unmodeled),
          do: :ok,
          else: {:error, {:unsupported_render_paths, ["services.ntp.servers"]}}

      _ ->
        :ok
    end
  end

  defp check_fortios_ntp_edit_ids(_vendor, _desired_ir, _observed_ir), do: :ok

  defp fortios_ntp_edit_ids_valid?(des_srvs, obs_srvs, unmodeled) do
    dup_des? = length(des_srvs) != length(Enum.uniq(des_srvs))
    dup_obs? = length(obs_srvs) != length(Enum.uniq(obs_srvs))

    if dup_des? or dup_obs? do
      false
    else
      case parse_fortios_ntp_unmodeled(unmodeled) do
        {:ok, srv_to_id} ->
          des_set = MapSet.new(des_srvs)

          Enum.all?(obs_srvs, &Map.has_key?(srv_to_id, &1)) and
            Enum.all?(Map.keys(srv_to_id), &MapSet.member?(des_set, &1))

        :error ->
          false
      end
    end
  end

  defp parse_fortios_ntp_unmodeled(unmodeled) when is_list(unmodeled) do
    unmodeled
    |> Enum.reduce_while({:ok, %{}, MapSet.new()}, fn
      %{
        "path" => ["config system ntp", "config ntpserver", "edit " <> id_raw | _],
        "tag" => tag,
        "raw" => raw
      },
      {:ok, srv_to_id, used_ids}
      when is_binary(id_raw) and is_binary(raw) ->
        parse_fortios_ntp_stanza(String.trim(id_raw), tag, raw, srv_to_id, used_ids)

      %{"path" => ["config system ntp", "config ntpserver", "edit " <> _ | _]}, _acc ->
        {:halt, :error}

      _other, acc ->
        {:cont, acc}
    end)
    |> case do
      {:ok, srv_to_id, _used_ids} -> {:ok, srv_to_id}
      :error -> :error
    end
  end

  defp parse_fortios_ntp_unmodeled(_), do: {:ok, %{}}

  defp parse_fortios_ntp_stanza(id_str, tag, raw, srv_to_id, used_ids) do
    if Regex.match?(~r/\A[1-9][0-9]{0,8}\z/, id_str) do
      edit_id = String.to_integer(id_str)
      trimmed = String.trim(raw)

      if tag == "set" and Regex.match?(~r/\Aset\s+server(?:\s|\z)/i, trimmed) do
        case Regex.run(~r/\Aset\s+server\s+(.+)\z/i, trimmed) do
          [_, val] ->
            srv = val |> String.trim() |> String.trim("\"") |> String.trim("'")

            if srv == "" or Map.has_key?(srv_to_id, srv) or MapSet.member?(used_ids, edit_id) do
              {:halt, :error}
            else
              {:cont, {:ok, Map.put(srv_to_id, srv, edit_id), MapSet.put(used_ids, edit_id)}}
            end

          _ ->
            {:halt, :error}
        end
      else
        {:cont, {:ok, srv_to_id, used_ids}}
      end
    else
      {:halt, :error}
    end
  end

  defp check_panos_ntp_slots("paloalto_panos", desired_ir, observed_ir) do
    case get_in(desired_ir, ["services", "ntp", "servers"]) do
      des_srvs when is_list(des_srvs) ->
        unmodeled = Map.get(observed_ir, "unmodeled_stanzas") || []

        has_unmodeled_ntp_addr? =
          Enum.any?(unmodeled, fn
            %{"tag" => "ntp-server-address"} -> true
            _ -> false
          end)

        if length(des_srvs) > 2 or has_unmodeled_ntp_addr?,
          do: {:error, {:unsupported_render_paths, ["services.ntp.servers"]}},
          else: :ok

      _ ->
        :ok
    end
  end

  defp check_panos_ntp_slots(_vendor, _desired_ir, _observed_ir), do: :ok

  defp check_entry_sequence_order(desired_ir, observed_ir) do
    with :ok <- check_collection_entry_order("acls", desired_ir, observed_ir) do
      check_collection_entry_order("prefix_lists", desired_ir, observed_ir)
    end
  end

  defp check_collection_entry_order(top_key, desired_ir, observed_ir) do
    obs_by_name = index_by_name(Map.get(observed_ir, top_key))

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
        Enum.map(Enum.take(des_entries, length(obs_entries)), &strip_line_spans/1) !=
          Enum.map(obs_entries, &strip_line_spans/1)

    non_ascending? or unseq_before_seq? or unseq_prefix_changed?
  end

  defp index_by_name(items) when is_list(items) do
    Enum.reduce(items, %{}, fn
      %{"name" => name} = item, acc when is_binary(name) -> Map.put_new(acc, name, item)
      _other, acc -> acc
    end)
  end

  defp index_by_name(_), do: %{}

  defp strip_line_spans(map) when is_map(map),
    do: map |> Map.delete("line_span") |> Map.new(fn {k, v} -> {k, strip_line_spans(v)} end)

  defp strip_line_spans(list) when is_list(list), do: Enum.map(list, &strip_line_spans/1)
  defp strip_line_spans(other), do: other
end
