defmodule ServiceRadar.Ingestion.TelemetryFields do
  @moduledoc """
  Binary field lists carried by OCSF events and single logs in edge batches.
  Uses OTLP AnyValue so timestamps remain signed integers and empty lists,
  objects, strings and nulls have distinct representations.
  """

  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Common.V1.KeyValueList

  @max_depth 32

  def decode(<<10, _::binary>> = bytes) do
    case KeyValueList.decode(bytes) do
      %KeyValueList{values: [_ | _] = values} -> {:ok, fields(values, 0)}
      _ -> {:error, :invalid_field_list}
    end
  rescue
    _ in [Protobuf.DecodeError, ArgumentError, FunctionClauseError, MatchError] ->
      {:error, :invalid_field_list}
  end

  def decode(_), do: {:error, :invalid_field_list}

  defp fields(values, depth) do
    Enum.reduce(values, %{}, fn %KeyValue{key: key, value: any}, acc ->
      if key == "" or Map.has_key?(acc, key), do: raise(ArgumentError, "duplicate or empty field")
      Map.put(acc, key, unpack(any, depth + 1))
    end)
  end

  defp unpack(_any, depth) when depth > @max_depth,
    do: raise(ArgumentError, "nesting limit exceeded")

  defp unpack(nil, _depth), do: nil
  defp unpack(%AnyValue{value: nil}, _depth), do: nil
  defp unpack(%AnyValue{value: {:kvlist_value, list}}, depth), do: fields(list.values, depth)

  defp unpack(%AnyValue{value: {:array_value, list}}, depth),
    do: Enum.map(list.values, &unpack(&1, depth + 1))

  defp unpack(%AnyValue{value: {:bytes_value, bytes}}, _depth), do: {:bytes, bytes}
  defp unpack(%AnyValue{value: {_, scalar}}, _depth), do: scalar
end
