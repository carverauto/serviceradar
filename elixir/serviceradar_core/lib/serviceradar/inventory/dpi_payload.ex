defmodule ServiceRadar.Inventory.DpiPayload do
  @moduledoc """
  Normalizes flat and nested `metadata.dpi` observations into validated
  protocol-keyed maps under `metadata["dpi"][<protocol>]`.

  Matches known trailing field suffixes from the right so dotted protocol
  identifiers such as `gnmi.candidate` remain intact without hardcoded atom
  lists.
  """

  alias ServiceRadar.Inventory.DpiProtocolCatalog

  @base "dpi"
  @max_protocols 128
  @field_suffixes [
    ".count",
    ".confidence",
    ".last_observed_at",
    ".first_observed_at",
    ".source",
    ".interface",
    ".profile_id",
    ".category"
  ]

  @spec enrich_metadata(map()) :: map()
  def enrich_metadata(metadata) when is_map(metadata) do
    nested =
      metadata
      |> get_map([@base, :dpi])
      |> normalize_nested_map()

    enriched =
      metadata
      |> observed_protocols(nested)
      |> Enum.take(@max_protocols)
      |> Enum.reduce(nested, fn protocol, acc ->
        payload = protocol_payload(metadata, nested, protocol)

        if map_size(payload) == 0 do
          acc
        else
          Map.put(acc, protocol, payload)
        end
      end)

    if map_size(enriched) == 0 do
      metadata
    else
      Map.put(metadata, @base, enriched)
    end
  end

  def enrich_metadata(_metadata), do: %{}

  defp normalize_nested_map(nested) do
    Enum.reduce(nested, %{}, fn {key, value}, acc ->
      with {:ok, normalized_key} <- DpiProtocolCatalog.normalize_key(key),
           true <- is_map(value) do
        Map.put(acc, normalized_key, value)
      else
        _ -> acc
      end
    end)
  end

  defp observed_protocols(metadata, nested) do
    nested_protocols =
      nested
      |> Map.keys()
      |> Enum.flat_map(&protocol_name/1)

    flat_protocols =
      metadata
      |> Map.keys()
      |> Enum.flat_map(&flat_protocol_from_key/1)

    explicit =
      metadata
      |> get_string(["#{@base}.protocol"])
      |> protocol_name()

    Enum.uniq(nested_protocols ++ flat_protocols ++ explicit)
  end

  defp flat_protocol_from_key(key) when is_binary(key) do
    prefix = "#{@base}."

    if String.starts_with?(key, prefix) do
      rest = String.replace_prefix(key, prefix, "")

      Enum.find_value(@field_suffixes, fn suffix ->
        if String.ends_with?(rest, suffix) do
          rest
          |> String.replace_suffix(suffix, "")
          |> protocol_name()
        end
      end) || []
    else
      []
    end
  end

  defp flat_protocol_from_key(_key), do: []

  defp protocol_payload(metadata, nested, protocol) do
    nested_protocol = get_map(nested, [protocol])

    nested_protocol
    |> maybe_put("count", dpi_integer(metadata, nested_protocol, protocol, "count"))
    |> maybe_put("confidence", dpi_number(metadata, nested_protocol, protocol, "confidence"))
    |> maybe_put(
      "last_observed_at",
      get_string(metadata, ["#{@base}.#{protocol}.last_observed_at"]) ||
        get_string(nested_protocol, ["last_observed_at"]) ||
        get_string(metadata, ["#{@base}.observed_at"])
    )
    |> maybe_put(
      "first_observed_at",
      get_string(metadata, ["#{@base}.#{protocol}.first_observed_at"]) ||
        get_string(nested_protocol, ["first_observed_at"])
    )
    |> maybe_put(
      "source",
      get_string(metadata, ["#{@base}.#{protocol}.source"]) ||
        get_string(nested_protocol, ["source"])
    )
    |> maybe_put(
      "interface",
      get_string(metadata, ["#{@base}.#{protocol}.interface"]) ||
        get_string(nested_protocol, ["interface"])
    )
    |> maybe_put(
      "profile_id",
      get_string(metadata, ["#{@base}.#{protocol}.profile_id"]) ||
        get_string(nested_protocol, ["profile_id"])
    )
    |> maybe_put(
      "category",
      get_string(metadata, ["#{@base}.#{protocol}.category"]) ||
        get_string(nested_protocol, ["category"])
    )
  end

  defp dpi_integer(metadata, nested_protocol, protocol, field) do
    metadata
    |> get_value(["#{@base}.#{protocol}.#{field}"])
    |> parse_integer()
    |> case do
      nil ->
        nested_protocol
        |> get_value([field])
        |> parse_integer()

      value ->
        value
    end
  end

  defp dpi_number(metadata, nested_protocol, protocol, field) do
    metadata
    |> get_value(["#{@base}.#{protocol}.#{field}"])
    |> parse_number()
    |> case do
      nil ->
        nested_protocol
        |> get_value([field])
        |> parse_number()

      value ->
        value
    end
  end

  defp protocol_name(value) do
    case DpiProtocolCatalog.normalize_key(value) do
      {:ok, key} -> [key]
      :error -> []
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp get_map(map, keys) do
    case get_value(map, keys) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp get_string(map, keys) do
    case get_value(map, keys) do
      value when is_binary(value) ->
        value |> String.trim() |> blank_to_nil()

      value when is_integer(value) ->
        Integer.to_string(value)

      value when is_float(value) ->
        Float.to_string(value)

      _ ->
        nil
    end
  end

  defp get_value(map, keys) when is_map(map) do
    Enum.find_value(keys, fn key ->
      case map do
        %{^key => value} -> value
        _ -> nil
      end
    end)
  end

  defp get_value(_map, _keys), do: nil

  defp parse_integer(value) when is_integer(value), do: value
  defp parse_integer(value) when is_float(value), do: trunc(value)

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp parse_integer(_value), do: nil

  defp parse_number(value) when is_float(value), do: value
  defp parse_number(value) when is_integer(value), do: value / 1

  defp parse_number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp parse_number(_value), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
