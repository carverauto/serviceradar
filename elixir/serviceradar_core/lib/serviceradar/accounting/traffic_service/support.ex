defmodule ServiceRadar.Accounting.TrafficService.Support do
  @moduledoc false

  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Analytics.StarRocks.Readers

  @bucket_seconds PercentileCalculator.bucket_seconds()

  @doc "Validates that a billing period window is positive, aligned to 5-minute UTC boundaries, and completed (`period_end <= now`)."
  @spec validate_finalizable_window(DateTime.t(), DateTime.t(), DateTime.t()) ::
          :ok
          | {:error, :invalid_period_window | :unaligned_period_window | :future_period_window}
  def validate_finalizable_window(
        %DateTime{} = start_dt,
        %DateTime{} = end_dt,
        %DateTime{} = now \\ DateTime.utc_now()
      ) do
    with :ok <- validate_aligned_window(start_dt, end_dt) do
      if DateTime.after?(end_dt, now) do
        {:error, :future_period_window}
      else
        :ok
      end
    end
  end

  @doc "Validates that a billing period window is positive and aligned to 5-minute UTC boundaries."
  @spec validate_aligned_window(DateTime.t(), DateTime.t()) ::
          :ok | {:error, :invalid_period_window | :unaligned_period_window}
  def validate_aligned_window(%DateTime{} = start_dt, %DateTime{} = end_dt) do
    with :ok <- validate_positive_window(start_dt, end_dt) do
      start_us = elem(start_dt.microsecond, 0)
      end_us = elem(end_dt.microsecond, 0)
      start_s = DateTime.to_unix(start_dt, :second)
      end_s = DateTime.to_unix(end_dt, :second)

      if start_us == 0 and end_us == 0 and rem(start_s, @bucket_seconds) == 0 and
           rem(end_s, @bucket_seconds) == 0 do
        :ok
      else
        {:error, :unaligned_period_window}
      end
    end
  end

  @spec validate_positive_window(DateTime.t(), DateTime.t()) ::
          :ok | {:error, :invalid_period_window}
  def validate_positive_window(%DateTime{} = start_dt, %DateTime{} = end_dt) do
    if DateTime.after?(end_dt, start_dt) do
      :ok
    else
      {:error, :invalid_period_window}
    end
  end

  @spec expected_bucket_count(DateTime.t(), DateTime.t()) :: integer()
  def expected_bucket_count(start_dt, end_dt) do
    div(DateTime.diff(end_dt, start_dt, :second), @bucket_seconds)
  end

  @spec require_device_uid(term()) :: {:ok, String.t()} | {:error, :missing_device_uid}
  def require_device_uid(uid) when is_binary(uid) do
    case String.trim(uid) do
      "" -> {:error, :missing_device_uid}
      trimmed -> {:ok, trimmed}
    end
  end

  def require_device_uid(_), do: {:error, :missing_device_uid}

  @spec port_key_from_map(map()) :: String.t()
  def port_key_from_map(p) do
    dev = Map.get(p, :device_uid, Map.get(p, "device_uid", ""))
    iface = Map.get(p, :interface_uid, Map.get(p, "interface_uid", ""))
    "#{dev}:#{iface}"
  end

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

  @spec iso_utc(DateTime.t()) :: String.t()
  def iso_utc(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")

  @spec escape_sql(term()) :: String.t()
  def escape_sql(str), do: String.replace(to_string(str), "'", "''")

  @spec to_number(term()) :: float()
  def to_number(n) when is_integer(n), do: n * 1.0
  def to_number(n) when is_float(n), do: n
  def to_number(%Decimal{} = d), do: Decimal.to_float(d)

  def to_number(bin) when is_binary(bin) do
    case Float.parse(bin) do
      {v, _} -> v
      :error -> 0.0
    end
  end

  def to_number(_), do: 0.0

  @spec to_non_neg_int(term()) :: non_neg_integer()
  def to_non_neg_int(n) when is_integer(n), do: max(0, n)
  def to_non_neg_int(n) when is_float(n), do: n |> max(0.0) |> round()
  def to_non_neg_int(%Decimal{} = d), do: d |> Decimal.to_float() |> max(0.0) |> round()
  def to_non_neg_int(bin) when is_binary(bin), do: bin |> to_number() |> max(0.0) |> round()
  def to_non_neg_int(_), do: 0
end
