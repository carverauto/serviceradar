defmodule ServiceRadar.Accounting.PowerService.Support do
  @moduledoc false

  alias ServiceRadar.Analytics.StarRocks.Readers

  @spec extract_meter_scope(map(), String.t(), String.t()) :: String.t()
  def extract_meter_scope(meta, norm_name, phase) do
    oid_index =
      (Map.get(meta, "oid_index") || "")
      |> to_string()
      |> String.trim()
      |> String.trim_leading(".")

    vendor = String.downcase(to_string(Map.get(meta, "power_vendor") || ""))
    parts = if oid_index == "", do: [], else: String.split(oid_index, ".", trim: true)

    cond do
      parts == [] ->
        "default"

      (vendor == "raritan" or String.contains?(norm_name, "measurementsinlet")) and
          length(parts) >= 2 ->
        "#{Enum.at(parts, 0)}.#{Enum.at(parts, 1)}"

      vendor == "vertiv" ->
        hd(parts)

      length(parts) == 1 and phase in ["A", "B", "C"] ->
        "default"

      length(parts) == 1 ->
        single = hd(parts)
        if single in ["0", "1"], do: "default", else: single

      phase in ["A", "B", "C"] ->
        parts |> Enum.drop(-1) |> Enum.join(".")

      true ->
        Enum.join(parts, ".")
    end
  end

  @spec normalize_power_value(term(), term(), map() | nil) :: float()
  def normalize_power_value(val, scale, meta) do
    is_counter? = String.downcase(to_string(Map.get(meta || %{}, "data_type", ""))) == "counter"
    if is_counter?, do: to_float(val) * parse_scale(scale), else: to_float(val)
  end

  @spec parse_scale(term()) :: float()
  def parse_scale(nil), do: 1.0
  def parse_scale(scale), do: to_float(scale)

  @spec energy_metric?(String.t(), String.t()) :: boolean()
  def energy_metric?(name, unit) do
    unit in ["kwh", "wh"] or String.contains?(name, "kwh") or String.contains?(name, "energy")
  end

  @spec active_power_metric?(String.t(), String.t()) :: boolean()
  def active_power_metric?(name, unit) do
    not energy_metric?(name, unit) and
      not String.contains?(name, "powerfactor") and
      not String.contains?(name, "apparent") and
      (unit in ["w", "kw"] or String.contains?(name, "power") or String.contains?(name, "watts") or
         String.contains?(name, "kw"))
  end

  @spec to_kw(float(), String.t(), String.t()) :: float()
  def to_kw(val, name, unit) do
    if unit == "kw" or (String.contains?(name, "kw") and not String.contains?(name, "kwh")) do
      val
    else
      val / 1000.0
    end
  end

  @spec merge_meta(term(), term()) :: map()
  def merge_meta(meta, tags) do
    Map.merge(decode_meta(tags), decode_meta(meta))
  end

  defp decode_meta(map) when is_map(map), do: map

  defp decode_meta(bin) when is_binary(bin) do
    case Jason.decode(bin) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_meta(_), do: %{}

  @spec active_backend(keyword()) :: :starrocks | :cnpg
  def active_backend(opts) do
    case Keyword.get(opts, :backend) || Readers.backend(:metrics) do
      :starrocks -> :starrocks
      _ -> :cnpg
    end
  end

  @spec ash_opts(keyword()) :: keyword()
  def ash_opts(opts) do
    opts
    |> Keyword.take([:actor, :scope])
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  @spec parse_telemetry_datetime(term()) :: {:ok, DateTime.t()} | {:error, term()}
  def parse_telemetry_datetime(%DateTime{} = dt), do: {:ok, dt}

  def parse_telemetry_datetime(%NaiveDateTime{} = ndt),
    do: {:ok, DateTime.from_naive!(ndt, "Etc/UTC")}

  def parse_telemetry_datetime(bin) when is_binary(bin) do
    trimmed = String.trim(bin)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case NaiveDateTime.from_iso8601(trimmed) do
          {:ok, ndt} -> {:ok, DateTime.from_naive!(ndt, "Etc/UTC")}
          _ -> {:error, {:invalid_timestamp, bin}}
        end
    end
  end

  def parse_telemetry_datetime(other), do: {:error, {:invalid_timestamp, other}}

  @spec to_unix(term()) :: integer()
  def to_unix(%DateTime{} = dt), do: DateTime.to_unix(dt, :second)
  def to_unix(unix) when is_integer(unix), do: unix
  def to_unix(_), do: 0

  @spec to_float(term()) :: float()
  def to_float(%Decimal{} = d), do: Decimal.to_float(d)
  def to_float(n) when is_integer(n), do: n * 1.0
  def to_float(n) when is_float(n), do: n

  def to_float(bin) when is_binary(bin) do
    case Float.parse(bin) do
      {v, _} -> v
      :error -> 0.0
    end
  end

  def to_float(_), do: 0.0

  @spec to_decimal(term()) :: Decimal.t()
  def to_decimal(%Decimal{} = d), do: d
  def to_decimal(n) when is_integer(n), do: Decimal.new(n)
  def to_decimal(n) when is_float(n), do: Decimal.from_float(n)
  def to_decimal(_), do: Decimal.new("0")

  @spec iso_utc(DateTime.t()) :: String.t()
  def iso_utc(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")

  @spec escape_sql(term()) :: String.t()
  def escape_sql(str), do: String.replace(to_string(str), "'", "''")
end
