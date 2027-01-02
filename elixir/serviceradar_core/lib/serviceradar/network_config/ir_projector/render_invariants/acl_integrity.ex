defmodule ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.AclIntegrity do
  @moduledoc """
  `R95` ACL entry integrity check: rejects partial structured edits to opaque
  `raw` ACL entries and inconsistent `raw` + structured ACL fields.
  """

  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.Structure

  @port_ops MapSet.new(~w(eq gt lt neq range))

  @spec check_opaque_acl_edits(map(), map()) ::
          :ok | {:error, {:opaque_acl_partial_edit, String.t()}}
  def check_opaque_acl_edits(desired_ir, observed_ir) do
    des_acls = Map.get(desired_ir, "acls")
    obs_by_name = Structure.index_by_name(Map.get(observed_ir, "acls"))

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
    opaque_acl_entry?(obs_e) and
      Structure.strip_line_spans(des_e) != Structure.strip_line_spans(obs_e)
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
end
