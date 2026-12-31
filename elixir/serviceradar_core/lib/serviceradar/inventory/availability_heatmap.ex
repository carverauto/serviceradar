defmodule ServiceRadar.Inventory.AvailabilityHeatmap do
  @moduledoc """
  Reconstructs a 365-day UTC calendar availability heatmap for a device from
  the active availability-history store (StarRocks when enabled, CNPG
  otherwise via `ServiceRadar.Analytics.StarRocks.Readers`).

  Continuous state intervals (`available`, `unavailable`, `unknown`) are
  reconstructed across UTC midnight boundaries by carrying forward the prior
  state across quiet days that have zero transition rows. Only history strictly
  before the first observed transition and explicit `unknown` intervals render
  in the neutral `unknown` (`no_data`) band and are excluded from the aggregate
  uptime percentage denominator.
  """

  alias ServiceRadar.Analytics.StarRocks.Readers

  @seconds_per_day 86_400

  @type band :: String.t()
  @type day_bucket :: %{
          date: String.t(),
          uptime_pct: float() | nil,
          band: band(),
          available_seconds: non_neg_integer(),
          downtime_seconds: non_neg_integer(),
          unknown_seconds: non_neg_integer(),
          covered: boolean()
        }

  @type heatmap :: %{
          device_uid: String.t(),
          backend: :starrocks | :cnpg,
          days: pos_integer(),
          window_start: String.t(),
          window_end: String.t(),
          aggregate_uptime_pct: float() | nil,
          total_downtime_seconds: non_neg_integer(),
          total_available_seconds: non_neg_integer(),
          covered_days: non_neg_integer(),
          unknown_days: non_neg_integer(),
          buckets: [day_bucket()]
        }

  @doc """
  Builds a daily UTC availability heatmap from a list of transition maps.

  Each transition map must carry `changed_at` (DateTime or ISO-8601 string) and
  `to_state` (`"available"`, `"unavailable"`, or `"unknown"`). Optional
  `from_state` and `from_since` help reconstruct history prior to the first
  in-window transition.

  Options:
    * `:days` - number of UTC calendar days ending on `as_of` (default: 365, clamped 1..366)
    * `:as_of` - UTC DateTime ending the window (default: `DateTime.utc_now/0`)
    * `:backend` - `:starrocks` or `:cnpg` (default: active backend via `Readers.backend/1`)
    * `:device_uid` - device UID label included in the returned map
    * `:initial_state` - optional prior state carried into the start of the window
  """
  @spec build([map()], keyword()) :: heatmap()
  def build(transitions, opts \\ []) when is_list(transitions) do
    days = opts |> Keyword.get(:days, 365) |> clamp_days()
    as_of = Keyword.get_lazy(opts, :as_of, &DateTime.utc_now/0)
    backend = Keyword.get_lazy(opts, :backend, fn -> active_backend() end)
    device_uid = Keyword.get(opts, :device_uid, "")
    initial_state = normalize_state(Keyword.get(opts, :initial_state))

    end_date = DateTime.to_date(as_of)
    start_date = Date.add(end_date, -(days - 1))
    window_start = DateTime.new!(start_date, ~T[00:00:00], "Etc/UTC")
    window_end = DateTime.new!(Date.add(end_date, 1), ~T[00:00:00], "Etc/UTC")
    effective_end = if DateTime.before?(as_of, window_end), do: as_of, else: window_end

    intervals = reconstruct_intervals(transitions, initial_state, window_start, effective_end)

    buckets =
      for offset <- 0..(days - 1) do
        date = Date.add(start_date, offset)
        day_start = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

        day_end =
          earliest(DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC"), effective_end)

        build_day_bucket(date, day_start, day_end, intervals)
      end

    total_available = Enum.reduce(buckets, 0, &(&1.available_seconds + &2))
    total_downtime = Enum.reduce(buckets, 0, &(&1.downtime_seconds + &2))
    total_observed = total_available + total_downtime
    covered_days = Enum.count(buckets, & &1.covered)
    unknown_days = length(buckets) - covered_days

    aggregate_uptime_pct =
      if total_observed > 0 do
        Float.round(total_available / total_observed * 100.0, 3)
      end

    %{
      device_uid: device_uid,
      backend: backend,
      days: days,
      window_start: Date.to_iso8601(start_date),
      window_end: Date.to_iso8601(end_date),
      aggregate_uptime_pct: aggregate_uptime_pct,
      total_downtime_seconds: total_downtime,
      total_available_seconds: total_available,
      covered_days: covered_days,
      unknown_days: unknown_days,
      buckets: buckets
    }
  end

  @doc """
  Fetches transitions from the active availability-history store (StarRocks when
  enabled, CNPG otherwise) via caller-provided backend loader callbacks and
  returns the built heatmap.
  """
  @spec load(
          String.t(),
          %{
            cnpg: (-> {:ok, [map()]} | {:error, term()}),
            starrocks: (-> {:ok, [map()]} | {:error, term()})
          },
          keyword()
        ) ::
          {:ok, heatmap()} | {:error, term()}
  def load(device_uid, loaders, opts \\ []) when is_binary(device_uid) and is_map(loaders) do
    backend = active_backend()

    case Readers.fetch(:availability_history, loaders) do
      {:ok, transitions} when is_list(transitions) ->
        {:ok, build(transitions, Keyword.merge(opts, device_uid: device_uid, backend: backend))}

      {:error, _} = err ->
        err
    end
  end

  @doc "Classifies a day's uptime percentage into the Observium-parity color band."
  @spec classify_band(float() | nil, non_neg_integer()) :: band()
  def classify_band(_pct, 0), do: "unknown"
  def classify_band(nil, _observed), do: "unknown"
  def classify_band(pct, _observed) when pct >= 100.0, do: "100"
  def classify_band(pct, _observed) when pct >= 99.9, do: "ge_99_9"
  def classify_band(pct, _observed) when pct >= 99.0, do: "ge_99"
  def classify_band(pct, _observed) when pct >= 95.0, do: "ge_95"
  def classify_band(_pct, _observed), do: "lt_95"

  defp active_backend do
    case Readers.backend(:availability_history) do
      :starrocks -> :starrocks
      _ -> :cnpg
    end
  end

  defp build_day_bucket(date, day_start, day_end, intervals) do
    d_start = DateTime.to_unix(day_start, :second)
    d_end = max(d_start, DateTime.to_unix(day_end, :second))
    span = max(0, d_end - d_start)

    {avail, down} =
      Enum.reduce(intervals, {0, 0}, fn {state, i_start, i_end}, {a_acc, d_acc} ->
        overlap = max(0, min(i_end, d_end) - max(i_start, d_start))

        case state do
          :available -> {a_acc + overlap, d_acc}
          :unavailable -> {a_acc, d_acc + overlap}
          _ -> {a_acc, d_acc}
        end
      end)

    observed = avail + down
    unknown = max(0, span - observed)

    uptime_pct =
      if observed > 0 do
        Float.round(avail / observed * 100.0, 3)
      end

    band = classify_band(uptime_pct, observed)

    %{
      date: Date.to_iso8601(date),
      uptime_pct: uptime_pct,
      band: band,
      available_seconds: avail,
      downtime_seconds: down,
      unknown_seconds: unknown,
      covered: observed > 0
    }
  end

  defp reconstruct_intervals(transitions, initial_state, window_start, effective_end) do
    ws = DateTime.to_unix(window_start, :second)
    we = DateTime.to_unix(effective_end, :second)

    parsed =
      transitions
      |> Enum.flat_map(fn row ->
        case parse_dt(get_field(row, :changed_at)) do
          {:ok, changed_at} ->
            [
              %{
                changed_at: changed_at,
                unix: DateTime.to_unix(changed_at, :second),
                to_state: normalize_state(get_field(row, :to_state)),
                from_state: normalize_state(get_field(row, :from_state)),
                from_since: parse_dt_or_nil(get_field(row, :from_since))
              }
            ]

          :error ->
            []
        end
      end)
      |> Enum.sort_by(& &1.unix)

    # Carry forward the latest state transition at or before window_start
    {prior, in_window} = Enum.split_while(parsed, &(&1.unix <= ws))

    start_state =
      case {List.last(prior), List.first(in_window)} do
        {%{to_state: state}, _} ->
          state

        {nil, %{from_state: state, from_since: %DateTime{} = fs}}
        when state in [:available, :unavailable] ->
          if DateTime.compare(fs, window_start) in [:lt, :eq], do: state, else: initial_state

        _ ->
          initial_state
      end

    # If the very first in-window transition carries a from_since inside the window
    # and we don't yet have a start_state, seed that interval too.
    seed_intervals =
      case {start_state, List.first(in_window)} do
        {:unknown, %{from_state: state, from_since: %DateTime{} = fs, unix: first_unix}}
        when state in [:available, :unavailable] ->
          fs_unix = max(ws, DateTime.to_unix(fs, :second))
          if fs_unix < first_unix, do: [{state, fs_unix, min(first_unix, we)}], else: []

        _ ->
          []
      end

    {intervals, final_state, final_unix} =
      Enum.reduce(in_window, {seed_intervals, start_state, ws}, fn tr,
                                                                   {acc, cur_state, cur_unix} ->
        clamped = min(tr.unix, we)

        acc =
          if cur_state in [:available, :unavailable] and clamped > cur_unix do
            [{cur_state, cur_unix, clamped} | acc]
          else
            acc
          end

        {acc, tr.to_state, clamped}
      end)

    intervals =
      if final_state in [:available, :unavailable] and we > final_unix do
        [{final_state, final_unix, we} | intervals]
      else
        intervals
      end

    Enum.reverse(intervals)
  end

  defp normalize_state(state) when state in [:available, "available", "up", true], do: :available

  defp normalize_state(state) when state in [:unavailable, "unavailable", "down", false],
    do: :unavailable

  defp normalize_state(_), do: :unknown

  defp parse_dt(%DateTime{} = dt), do: {:ok, dt}

  defp parse_dt(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_dt(_), do: :error

  defp parse_dt_or_nil(val) do
    case parse_dt(val) do
      {:ok, dt} -> dt
      :error -> nil
    end
  end

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp earliest(a, b), do: if(DateTime.before?(a, b), do: a, else: b)

  defp clamp_days(days) when is_integer(days), do: days |> max(1) |> min(366)
  defp clamp_days(_), do: 365

  @doc false
  def seconds_per_day, do: @seconds_per_day
end
