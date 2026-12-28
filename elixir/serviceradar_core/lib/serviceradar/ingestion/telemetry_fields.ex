defmodule ServiceRadar.Ingestion.TelemetryFields do
  @moduledoc """
  Binary field lists carried by OCSF events and single logs in edge batches.
  Uses OTLP AnyValue so timestamps remain signed integers and empty lists,
  objects, strings and nulls have distinct representations.
  """

  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.ArrayValue
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Common.V1.KeyValueList

  def decode(<<10, _::binary>> = bytes) do
    case KeyValueList.decode(bytes) do
      %KeyValueList{values: [_ | _] = values} -> {:ok, fields(values)}
      _ -> {:error, :invalid_field_list}
    end
  rescue
    _ in [Protobuf.DecodeError, ArgumentError, FunctionClauseError, MatchError] ->
      {:error, :invalid_field_list}
  end

  def decode(_), do: {:error, :invalid_field_list}

  def encode!(map) do
    KeyValueList.encode(%KeyValueList{values: attributes(map)})
  end

  def attributes(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {key, _} -> to_string(key) end)
    |> Enum.map(fn {key, v} -> %KeyValue{key: to_string(key), value: value(v)} end)
  end

  def attributes(_), do: []

  def value(nil), do: %AnyValue{}
  def value(s) when is_binary(s), do: %AnyValue{value: {:string_value, s}}

  def value(i) when is_integer(i) and i in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
    do: %AnyValue{value: {:int_value, i}}

  def value(i) when is_integer(i), do: value(Integer.to_string(i))
  def value(f) when is_float(f), do: %AnyValue{value: {:double_value, f}}
  def value(b) when is_boolean(b), do: %AnyValue{value: {:bool_value, b}}

  def value(map) when is_map(map),
    do: %AnyValue{value: {:kvlist_value, %KeyValueList{values: attributes(map)}}}

  def value(items) when is_list(items),
    do: %AnyValue{value: {:array_value, %ArrayValue{values: Enum.map(items, &value/1)}}}

  def fields(values) do
    Enum.reduce(values, %{}, fn %KeyValue{key: key, value: any}, acc ->
      if key == "" or Map.has_key?(acc, key), do: raise(ArgumentError, "duplicate or empty field")
      Map.put(acc, key, unpack(any))
    end)
  end

  defp unpack(nil), do: nil
  defp unpack(%AnyValue{value: nil}), do: nil
  defp unpack(%AnyValue{value: {:kvlist_value, list}}), do: fields(list.values)
  defp unpack(%AnyValue{value: {:array_value, list}}), do: Enum.map(list.values, &unpack/1)
  defp unpack(%AnyValue{value: {:bytes_value, bytes}}), do: Base.encode64(bytes)
  defp unpack(%AnyValue{value: {_, scalar}}), do: scalar
end
