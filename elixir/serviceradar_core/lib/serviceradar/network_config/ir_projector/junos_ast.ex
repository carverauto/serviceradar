defmodule ServiceRadar.NetworkConfig.IrProjector.JunosAst do
  @moduledoc """
  Bounded conversion of Juniper Junos `brace` ASTs (`show configuration | no-more`)
  into canonical `set`-format AST tries for projection via `juniper_junos_set`.
  """

  @max_junos_set_depth 64
  @max_junos_set_nodes 250_000
  @max_junos_set_bytes 32 * 1024 * 1024

  @spec junos_brace_ast_to_set_ast(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def junos_brace_ast_to_set_ast(%{"root" => root} = brace_ast, opts \\ []) when is_map(root) do
    root_span = Map.get(root, "line_span", %{"start_line" => 1, "end_line" => 1})

    state = %{
      trie: new_trie_node("", %{}, root_span, ""),
      nodes: 1,
      bytes: 0,
      max_depth: Keyword.get(opts, :max_depth, @max_junos_set_depth),
      max_nodes: Keyword.get(opts, :max_nodes, @max_junos_set_nodes),
      max_bytes: Keyword.get(opts, :max_bytes, @max_junos_set_bytes)
    }

    with {:ok, final_state} <-
           walk_brace_children(Map.get(root, "children", []), [], 0, false, state) do
      set_root = materialize_trie(final_state.trie, [], true)

      {:ok,
       brace_ast
       |> Map.put("syntax_family", "set")
       |> Map.put("root", set_root)
       |> Map.put("node_count", final_state.nodes)}
    end
  end

  defp new_trie_node(tag, attrs, span, raw) do
    %{
      tag: tag,
      attrs: attrs,
      line_span: span,
      raw: raw,
      children_order: [],
      children_map: %{}
    }
  end

  defp walk_brace_children(children, prefix_tokens, prefix_depth, inherited_inactive?, state) do
    Enum.reduce_while(children, {:ok, state}, fn node, {:ok, acc} ->
      seg = node |> Map.get("path", []) |> List.last() |> to_string()
      node_children = Map.get(node, "children", [])
      span = Map.get(node, "line_span", %{"start_line" => 1, "end_line" => 1})
      raw = Map.get(node, "raw", "")
      remaining = acc.max_depth - prefix_depth

      case parse_junos_segment(seg, remaining) do
        {:ok, seg_tokens, seg_len, seg_inactive?} ->
          inactive? = inherited_inactive? or seg_inactive?
          full_tokens = prefix_tokens ++ seg_tokens
          full_depth = prefix_depth + seg_len

          result =
            if node_children == [] do
              if full_depth == 0 do
                {:ok, acc}
              else
                op = if inactive?, do: "deactivate", else: "set"
                insert_bounded_leaf(acc, full_tokens, op, raw, span)
              end
            else
              walk_brace_children(node_children, full_tokens, full_depth, inactive?, acc)
            end

          case result do
            {:ok, next_acc} -> {:cont, {:ok, next_acc}}
            {:error, _} = err -> {:halt, err}
          end

        {:bracketed, leaf_seg, seg_inactive?} ->
          if node_children == [] do
            trimmed_leaf = String.trim(leaf_seg)

            if trimmed_leaf == "" do
              {:cont, {:ok, acc}}
            else
              op = if inherited_inactive? or seg_inactive?, do: "deactivate", else: "set"
              unm_tokens = prefix_tokens ++ [trimmed_leaf]

              case insert_bounded_leaf(acc, unm_tokens, op, raw, span) do
                {:ok, next_acc} -> {:cont, {:ok, next_acc}}
                {:error, _} = err -> {:halt, err}
              end
            end
          else
            {:halt, {:error, {:junos_ast_limit_exceeded, :max_depth}}}
          end

        {:error, :max_depth} ->
          {:halt, {:error, {:junos_ast_limit_exceeded, :max_depth}}}
      end
    end)
  end

  defp parse_junos_segment(seg, max_tokens) do
    trimmed = String.trim(seg)

    {rest, inactive?} =
      if String.starts_with?(trimmed, "inactive:") do
        {trimmed |> String.trim_leading("inactive:") |> String.trim_leading(), true}
      else
        {trimmed, false}
      end

    if max_tokens <= 0 do
      {:error, :max_depth}
    else
      case tokenize_junos_line(rest, max_tokens) do
        {:ok, tokens, count} -> {:ok, tokens, count, inactive?}
        :bracketed -> {:bracketed, String.trim_trailing(rest, ";"), inactive?}
        :max_depth -> {:error, :max_depth}
      end
    end
  end

  defp tokenize_junos_line(str, max_tokens) do
    str
    |> String.trim_trailing(";")
    |> do_tokenize([], 0, "", nil, false, max_tokens)
  end

  defp do_tokenize("", acc, count, cur, _quote, _esc, max_tokens) do
    if cur == "" do
      {:ok, Enum.reverse(acc), count}
    else
      if count + 1 > max_tokens,
        do: :max_depth,
        else: {:ok, Enum.reverse([cur | acc]), count + 1}
    end
  end

  defp do_tokenize(<<ch::utf8, rest::binary>>, acc, count, cur, quote_ch, true, max_tokens) do
    do_tokenize(rest, acc, count, cur <> <<ch::utf8>>, quote_ch, false, max_tokens)
  end

  defp do_tokenize(<<"\\", rest::binary>>, acc, count, cur, ?", false, max_tokens) do
    do_tokenize(rest, acc, count, cur, ?", true, max_tokens)
  end

  defp do_tokenize(<<ch::utf8, rest::binary>>, acc, count, cur, quote_ch, false, max_tokens)
       when not is_nil(quote_ch) do
    if ch == quote_ch,
      do: do_tokenize(rest, acc, count, cur, nil, false, max_tokens),
      else: do_tokenize(rest, acc, count, cur <> <<ch::utf8>>, quote_ch, false, max_tokens)
  end

  defp do_tokenize(<<ch::utf8, _rest::binary>>, _acc, _count, _cur, nil, false, _max_tokens)
       when ch in [?[, ?]] do
    :bracketed
  end

  defp do_tokenize(<<ch::utf8, rest::binary>>, acc, count, cur, nil, false, max_tokens)
       when ch in [?", ?'] do
    do_tokenize(rest, acc, count, cur, ch, false, max_tokens)
  end

  defp do_tokenize(<<ch::utf8, rest::binary>>, acc, count, cur, nil, false, max_tokens)
       when ch in [?\s, ?\t, ?\n, ?\r] do
    if cur == "" do
      do_tokenize(rest, acc, count, "", nil, false, max_tokens)
    else
      if count + 1 > max_tokens,
        do: :max_depth,
        else: do_tokenize(rest, [cur | acc], count + 1, "", nil, false, max_tokens)
    end
  end

  defp do_tokenize(<<ch::utf8, rest::binary>>, acc, count, cur, nil, false, max_tokens) do
    do_tokenize(rest, acc, count, cur <> <<ch::utf8>>, nil, false, max_tokens)
  end

  defp insert_bounded_leaf(state, tokens, op, raw, span) do
    case insert_trie(
           state.trie,
           tokens,
           0,
           op,
           raw,
           span,
           state.nodes,
           state.bytes,
           state.max_nodes,
           state.max_bytes
         ) do
      {:ok, next_trie, next_nodes, next_bytes} ->
        {:ok, %{state | trie: next_trie, nodes: next_nodes, bytes: next_bytes}}

      {:error, _} = err ->
        err
    end
  end

  defp insert_trie(node, [head], path_bytes, op, raw, span, nodes, bytes, max_nodes, max_bytes) do
    seg_path_bytes = path_bytes + byte_size(head)
    add_bytes = seg_path_bytes + byte_size(head) + byte_size(raw)
    next_nodes = nodes + 1
    next_bytes = bytes + add_bytes

    cond do
      next_nodes > max_nodes ->
        {:error, {:junos_ast_limit_exceeded, :max_nodes}}

      next_bytes > max_bytes ->
        {:error, {:junos_ast_limit_exceeded, :max_bytes}}

      true ->
        leaf_key = {:leaf, head, nodes}
        leaf = new_trie_node(head, %{"op" => op}, span, raw)

        updated = %{
          node
          | children_order: [leaf_key | node.children_order],
            children_map: Map.put(node.children_map, leaf_key, leaf)
        }

        {:ok, updated, next_nodes, next_bytes}
    end
  end

  defp insert_trie(
         node,
         [head | tail],
         path_bytes,
         op,
         raw,
         span,
         nodes,
         bytes,
         max_nodes,
         max_bytes
       ) do
    seg_path_bytes = path_bytes + byte_size(head)
    dir_key = {:dir, head}

    case Map.get(node.children_map, dir_key) do
      nil ->
        next_nodes = nodes + 1
        next_bytes = bytes + seg_path_bytes + byte_size(head)

        cond do
          next_nodes > max_nodes ->
            {:error, {:junos_ast_limit_exceeded, :max_nodes}}

          next_bytes > max_bytes ->
            {:error, {:junos_ast_limit_exceeded, :max_bytes}}

          true ->
            child = new_trie_node(head, %{}, span, "")

            with {:ok, next_child, final_nodes, final_bytes} <-
                   insert_trie(
                     child,
                     tail,
                     seg_path_bytes,
                     op,
                     raw,
                     span,
                     next_nodes,
                     next_bytes,
                     max_nodes,
                     max_bytes
                   ) do
              updated = %{
                node
                | children_order: [dir_key | node.children_order],
                  children_map: Map.put(node.children_map, dir_key, next_child)
              }

              {:ok, updated, final_nodes, final_bytes}
            end
        end

      existing ->
        updated_existing = %{existing | line_span: expand_span(existing.line_span, span)}

        with {:ok, next_child, final_nodes, final_bytes} <-
               insert_trie(
                 updated_existing,
                 tail,
                 seg_path_bytes,
                 op,
                 raw,
                 span,
                 nodes,
                 bytes,
                 max_nodes,
                 max_bytes
               ) do
          {:ok, %{node | children_map: Map.put(node.children_map, dir_key, next_child)},
           final_nodes, final_bytes}
        end
    end
  end

  defp materialize_trie(node, path, root?) do
    children =
      node.children_order
      |> Enum.reverse()
      |> Enum.map(fn key ->
        child = Map.fetch!(node.children_map, key)
        materialize_trie(child, path ++ [child.tag], false)
      end)

    %{
      "path" => path,
      "tag" => if(root?, do: "root", else: node.tag),
      "attrs" => node.attrs,
      "line_span" => node.line_span,
      "children" => children,
      "raw" => node.raw
    }
  end

  defp expand_span(%{"start_line" => s1, "end_line" => e1}, %{
         "start_line" => s2,
         "end_line" => e2
       }) do
    %{"start_line" => min(s1, s2), "end_line" => max(e1, e2)}
  end

  defp expand_span(_, span), do: span
end
