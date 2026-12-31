defmodule ServiceRadar.NetworkConfig.Diff do
  @moduledoc """
  Line-anchored unified/side-by-side diff engine with inline word highlights
  and stanza-level drift computation backed by `network_config_nif`, with a
  pure-Elixir fallback when NIF compilation is disabled in unit shards.
  """

  alias ServiceRadar.NetworkConfig.Native

  @spec diff_configs(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def diff_configs(from_body, to_body, opts \\ [])
      when is_binary(from_body) and is_binary(to_body) do
    context_lines = Keyword.get(opts, :context_lines, 3)

    try do
      case Native.diff_configs_json(from_body, to_body, context_lines) do
        {:ok, json} -> json |> Jason.decode() |> format_decode_result()
        {:error, reason} -> {:error, reason}
      end
    rescue
      _ -> {:ok, fallback_diff(from_body, to_body, context_lines)}
    end
  end

  @spec diff_stanzas([map()], [map()]) :: {:ok, [map()]} | {:error, String.t()}
  def diff_stanzas(prev_stanzas, next_stanzas)
      when is_list(prev_stanzas) and is_list(next_stanzas) do
    prev_encoded = Jason.encode!(Enum.map(prev_stanzas, &stanza_wire/1))
    next_encoded = Jason.encode!(Enum.map(next_stanzas, &stanza_wire/1))

    case Native.diff_stanzas_json(prev_encoded, next_encoded) do
      {:ok, json} -> json |> Jason.decode() |> format_decode_result()
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:ok, fallback_stanza_drift(prev_stanzas, next_stanzas)}
  end

  defp stanza_wire(stanza) do
    %{
      stanza_kind: Map.get(stanza, :stanza_kind) || Map.get(stanza, "stanza_kind"),
      stanza_key: Map.get(stanza, :stanza_key) || Map.get(stanza, "stanza_key"),
      parent_stanza_key:
        Map.get(stanza, :parent_stanza_key) || Map.get(stanza, "parent_stanza_key"),
      ordinal: Map.get(stanza, :ordinal) || Map.get(stanza, "ordinal") || 0,
      line_start: Map.get(stanza, :line_start) || Map.get(stanza, "line_start") || 1,
      line_end: Map.get(stanza, :line_end) || Map.get(stanza, "line_end") || 1,
      body_hash: Map.get(stanza, :body_hash) || Map.get(stanza, "body_hash") || "",
      body: Map.get(stanza, :body) || Map.get(stanza, "body") || "",
      facts_json: Map.get(stanza, :facts_json) || Map.get(stanza, "facts_json") || "{}"
    }
  end

  defp fallback_stanza_drift(prev_stanzas, next_stanzas) do
    key_fn = fn s ->
      {
        Map.get(s, :stanza_kind) || Map.get(s, "stanza_kind"),
        Map.get(s, :parent_stanza_key) || Map.get(s, "parent_stanza_key"),
        Map.get(s, :stanza_key) || Map.get(s, "stanza_key")
      }
    end

    prev_map = Map.new(prev_stanzas, &{key_fn.(&1), &1})
    next_map = Map.new(next_stanzas, &{key_fn.(&1), &1})

    (Map.keys(prev_map) ++ Map.keys(next_map))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn {kind, parent, stanza_key} = key ->
      prev = Map.get(prev_map, key)
      curr = Map.get(next_map, key)
      prev_hash = prev && (Map.get(prev, :body_hash) || Map.get(prev, "body_hash"))
      curr_hash = curr && (Map.get(curr, :body_hash) || Map.get(curr, "body_hash"))

      {change_type, changed} =
        cond do
          is_nil(prev) -> {"added", true}
          is_nil(curr) -> {"removed", true}
          prev_hash != curr_hash -> {"modified", true}
          true -> {"unchanged", false}
        end

      %{
        "stanza_kind" => kind,
        "parent_stanza_key" => parent,
        "stanza_key" => stanza_key,
        "change_type" => change_type,
        "changed" => changed,
        "body_hash" => curr_hash,
        "previous_body_hash" => prev_hash
      }
    end)
  end

  defp fallback_diff(from_body, to_body, _context_lines) do
    old_lines = String.split(from_body, "\n", trim: false)
    new_lines = String.split(to_body, "\n", trim: false)

    old_lines =
      if String.ends_with?(from_body, "\n"), do: Enum.drop(old_lines, -1), else: old_lines

    new_lines =
      if String.ends_with?(to_body, "\n"), do: Enum.drop(new_lines, -1), else: new_lines

    ops = List.myers_difference(old_lines, new_lines)

    {lines, added, removed, _, _} =
      Enum.reduce(ops, {[], 0, 0, 1, 1}, fn {op, chunk}, {acc, a, r, oi, ni} ->
        Enum.reduce(chunk, {acc, a, r, oi, ni}, fn text, {acc2, a2, r2, oi2, ni2} ->
          case op do
            :eq ->
              entry = %{
                "kind" => "context",
                "old_line" => oi2,
                "new_line" => ni2,
                "text" => text,
                "word_spans" => []
              }

              {[entry | acc2], a2, r2, oi2 + 1, ni2 + 1}

            :del ->
              entry = %{
                "kind" => "removed",
                "old_line" => oi2,
                "new_line" => nil,
                "text" => text,
                "word_spans" => []
              }

              {[entry | acc2], a2, r2 + 1, oi2 + 1, ni2}

            :ins ->
              entry = %{
                "kind" => "added",
                "old_line" => nil,
                "new_line" => ni2,
                "text" => text,
                "word_spans" => []
              }

              {[entry | acc2], a2 + 1, r2, oi2, ni2 + 1}
          end
        end)
      end)

    ordered = Enum.reverse(lines)

    hunks =
      if added == 0 and removed == 0 do
        []
      else
        [
          %{
            "old_start" => 1,
            "old_count" => length(old_lines),
            "new_start" => 1,
            "new_count" => length(new_lines),
            "lines" => ordered
          }
        ]
      end

    patch =
      if hunks == [] do
        ""
      else
        body =
          Enum.map_join(ordered, "\n", fn l ->
            prefix =
              case l["kind"] do
                "added" -> "+"
                "removed" -> "-"
                _ -> " "
              end

            prefix <> l["text"]
          end)

        "--- a/config\n+++ b/config\n@@ -1,#{length(old_lines)} +1,#{length(new_lines)} @@\n" <>
          body <> "\n"
      end

    %{
      "lines_added" => added,
      "lines_removed" => removed,
      "unified_patch" => patch,
      "hunks" => hunks
    }
  end

  defp format_decode_result({:ok, val}), do: {:ok, val}
  defp format_decode_result({:error, err}), do: {:error, Exception.message(err)}
end
