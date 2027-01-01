defmodule ServiceRadar.Routing.Queries.Helpers do
  @moduledoc false

  import Ecto.Query, only: [where: 3]

  alias ServiceRadar.Analytics.StarRocks.Destination

  @default_limit 100
  @max_limit 1_000

  def normalize_vrf(nil), do: "default"
  def normalize_vrf(""), do: "default"
  def normalize_vrf(vrf), do: to_string(vrf)

  def active_telemetry_backend(opts) do
    Keyword.get_lazy(opts, :telemetry_backend, fn ->
      if Destination.enabled?(), do: :starrocks, else: :cnpg
    end)
  end

  def safe_query(repo, sql, params) do
    repo.query(sql, params)
  rescue
    _ -> {:error, :query_failed}
  end

  def quote_id(value) when is_binary(value) do
    if value =~ ~r/^[A-Za-z0-9:_.\/-]+$/, do: ["'#{value}'"], else: []
  end

  def quote_id(_), do: []

  def blank_to_nil(nil), do: nil

  def blank_to_nil(val) do
    trimmed = val |> to_string() |> String.trim()
    if trimmed == "", do: nil, else: trimmed
  end

  def parse_optional_bool(val) when val in [true, "true", "1"], do: true
  def parse_optional_bool(val) when val in [false, "false", "0"], do: false
  def parse_optional_bool(_), do: nil

  def to_count(v) when is_integer(v) and v >= 0, do: v
  def to_count(v) when is_float(v) and v >= 0.0, do: trunc(v)

  def to_count(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end

  def to_count(_), do: 0

  def maybe_eq(query, _field, nil), do: query
  def maybe_eq(query, _field, ""), do: query
  def maybe_eq(query, field, value), do: where(query, [r], field(r, ^field) == ^to_string(value))

  def maybe_int_eq(query, _field, nil), do: query
  def maybe_int_eq(query, _field, ""), do: query

  def maybe_int_eq(query, field, value) when is_integer(value) do
    where(query, [r], field(r, ^field) == ^value)
  end

  def maybe_int_eq(query, field, value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> where(query, [r], field(r, ^field) == ^int)
      _ -> query
    end
  end

  def maybe_bool_eq(query, _field, nil), do: query
  def maybe_bool_eq(query, _field, ""), do: query

  def maybe_bool_eq(query, field, val) when val in [true, "true", "1"],
    do: where(query, [r], field(r, ^field) == true)

  def maybe_bool_eq(query, field, val) when val in [false, "false", "0"],
    do: where(query, [r], field(r, ^field) == false)

  def maybe_bool_eq(query, _field, _), do: query

  def clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)

  def clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {int, ""} when int > 0 -> min(int, @max_limit)
      _ -> @default_limit
    end
  end

  def clamp_limit(_), do: @default_limit

  def clamp_offset(offset) when is_integer(offset) and offset >= 0, do: offset

  def clamp_offset(offset) when is_binary(offset) do
    case Integer.parse(String.trim(offset)) do
      {int, ""} when int >= 0 -> int
      _ -> 0
    end
  end

  def clamp_offset(_), do: 0

  def get_param(filters, key) when is_list(filters), do: Keyword.get(filters, key)

  def get_param(filters, key) when is_map(filters),
    do: Map.get(filters, key) || Map.get(filters, Atom.to_string(key))
end
