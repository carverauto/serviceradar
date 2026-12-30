defmodule ServiceRadarWebNG.SRQL.Inputs do
  @moduledoc false

  def decode_params(params) when is_list(params) do
    params
    |> Enum.reduce_while({:ok, []}, fn param, {:ok, acc} ->
      case decode_param(param) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, decoded} -> {:ok, Enum.reverse(decoded)}
      {:error, reason} -> {:error, reason}
    end
  end

  def decode_params(_), do: {:error, :invalid_srql_params}

  # `@doc false` (rather than `defp`) so `decode_param/1` can be exercised
  # directly by a `:db_free` unit test, matching `session_setup_sql/0` below.
  @doc false
  def decode_param(%{"t" => "text", "v" => value}) when is_binary(value), do: {:ok, value}

  def decode_param(%{"t" => "bool", "v" => value}) when is_boolean(value), do: {:ok, value}
  def decode_param(%{"t" => "int", "v" => value}) when is_integer(value), do: {:ok, value}

  def decode_param(%{"t" => "int_array", "v" => values}) when is_list(values) do
    if Enum.all?(values, &is_integer/1) do
      {:ok, values}
    else
      {:error, :invalid_int_array_param}
    end
  end

  def decode_param(%{"t" => "float", "v" => value}) when is_float(value), do: {:ok, value}
  def decode_param(%{"t" => "float", "v" => value}) when is_integer(value), do: {:ok, value / 1}

  def decode_param(%{"t" => "text_array", "v" => values}) when is_list(values) do
    if Enum.all?(values, &is_binary/1) do
      {:ok, values}
    else
      {:error, :invalid_text_array_param}
    end
  end

  def decode_param(%{"t" => "timestamptz", "v" => value}) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> {:error, :invalid_timestamptz_param}
    end
  end

  def decode_param(%{"t" => "date", "v" => value}) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, :invalid_date_param}
    end
  end

  def decode_param(%{"t" => "uuid", "v" => value}) when is_binary(value) do
    # UUID is passed as a string, but Postgrex expects 16-byte binary
    # Use Ecto.UUID.dump to convert string to binary format
    case Ecto.UUID.dump(value) do
      {:ok, binary_uuid} -> {:ok, binary_uuid}
      :error -> {:error, :invalid_uuid_param}
    end
  end

  def decode_param(%{"t" => type, "v" => value}) when type in ["inet", "cidr"] and is_binary(value) do
    case ServiceRadar.Types.Cidr.dump_to_native(value, []) do
      {:ok, inet} -> {:ok, inet}
      _ -> {:error, :invalid_inet_param}
    end
  end

  def decode_param(_), do: {:error, :invalid_srql_param}

  # Backend routing is a server-side decision: a request-supplied "mode" is
  # ignored so a caller cannot read a warehouse dataset from CNPG or skip the
  # rollup-freshness gate.
  def normalize_request(%{"query" => query} = request) when is_binary(query) do
    limit = parse_limit(Map.get(request, "limit"))
    cursor = normalize_optional_string(Map.get(request, "cursor"))
    direction = normalize_direction(Map.get(request, "direction"))
    {:ok, query, limit, cursor, direction}
  end

  def normalize_request(%{query: query} = request) when is_binary(query) do
    limit = parse_limit(Map.get(request, :limit))
    cursor = normalize_optional_string(Map.get(request, :cursor))
    direction = normalize_direction(Map.get(request, :direction))
    {:ok, query, limit, cursor, direction}
  end

  def normalize_request(_request) do
    {:error, "missing required field: query"}
  end

  def parse_limit(nil), do: nil
  def parse_limit(limit) when is_integer(limit), do: limit

  def parse_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {value, ""} -> value
      _ -> nil
    end
  end

  def normalize_optional_string(nil), do: nil
  def normalize_optional_string(""), do: nil
  def normalize_optional_string(value) when is_binary(value), do: value
  def normalize_optional_string(value), do: to_string(value)

  def normalize_direction(nil), do: nil

  def normalize_direction(direction) when direction in ["next", "prev"] do
    direction
  end

  def normalize_direction(direction) when direction in [:next, :prev] do
    Atom.to_string(direction)
  end

  def normalize_direction(_direction), do: nil
end
