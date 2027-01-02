defmodule ServiceRadar.NetworkConfig.Diff do
  @moduledoc """
  Line-anchored unified/side-by-side diff engine with inline word highlights
  and stanza-level drift computation backed by `network_config_nif`.
  """

  alias ServiceRadar.NetworkConfig.Native

  @spec diff_configs(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def diff_configs(from_body, to_body, opts \\ [])
      when is_binary(from_body) and is_binary(to_body) do
    context_lines = opts |> Keyword.get(:context_lines, 3) |> max(0)

    case Native.diff_configs_json(from_body, to_body, context_lines) do
      {:ok, json} -> json |> Jason.decode() |> format_decode_result()
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> handle_nif_error(error)
  end

  @spec diff_yang(String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def diff_yang(from_body, to_body) when is_binary(from_body) and is_binary(to_body) do
    case Native.diff_yang_json(from_body, to_body) do
      {:ok, json} -> json |> Jason.decode() |> format_decode_result()
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> handle_nif_error(error)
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
    error -> handle_nif_error(error)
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
      yang_path: Map.get(stanza, :yang_path) || Map.get(stanza, "yang_path"),
      config_format: Map.get(stanza, :config_format) || Map.get(stanza, "config_format"),
      facts_json: Map.get(stanza, :facts_json) || Map.get(stanza, "facts_json") || "{}"
    }
  end

  defp format_decode_result({:ok, val}), do: {:ok, val}
  defp format_decode_result({:error, err}), do: {:error, Exception.message(err)}

  defp handle_nif_error(error) do
    message = Exception.message(error)

    if String.contains?(message, "nif") do
      {:error, "network config nif is not loaded"}
    else
      {:error, message}
    end
  end
end
