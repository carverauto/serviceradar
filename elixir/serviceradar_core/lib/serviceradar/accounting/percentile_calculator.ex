defmodule ServiceRadar.Accounting.PercentileCalculator do
  @moduledoc """
  Deterministic exact discrete nearest-rank 95th-percentile billing engine.

  Enforces one canonical 4-step convention reproduced identically across CNPG
  and StarRocks:

    1. Derive per-second rates from cumulative SNMP octet counters using
       elapsed time, counter width (32-bit/64-bit), wrap detection, and reset
       suppression, then align to 5-minute UTC buckets (`floor(unix_s / 300) * 300`)
       and compute each member port's independent mean `in_bps` and `out_bps`.
    2. Sum per-port mean rates across member ports for each bucket. Exclude
       buckets where zero member ports reported from `N`, and treat missing
       members in partially observed buckets as `0 bps` while counting them in
       `incomplete_bucket_count`.
    3. Apply directional selection per bucket according to `calculation_method`:
       `max_in_out_5m`, `combined_5m`, `in_only_5m`, or `out_only_5m`.
    4. Select the exact discrete nearest-rank value at 1-based sorted index
       `ceil(0.95 * N)`. Continuous (`percentile_cont`) and approximate
       (`percentile_approx`) percentiles are forbidden.
  """

  alias ServiceRadar.Accounting.PercentileCalculator.Backbone
  alias ServiceRadar.Accounting.PercentileCalculator.Buckets
  alias ServiceRadar.Accounting.PercentileCalculator.CounterRate
  alias ServiceRadar.Accounting.PercentileCalculator.SQL

  @bucket_seconds Buckets.bucket_seconds()
  @lookback_seconds 900
  @valid_methods Buckets.valid_methods()

  @type calculation_method :: String.t()

  @type sample :: %{
          required(:timestamp) => DateTime.t() | integer(),
          required(:port_key) => String.t(),
          optional(:in_bps) => number() | nil,
          optional(:out_bps) => number() | nil,
          optional(:in_octets_delta) => number() | nil,
          optional(:out_octets_delta) => number() | nil,
          optional(:in_octets) => number() | nil,
          optional(:out_octets) => number() | nil,
          optional(:counter_width) => pos_integer() | nil,
          optional(:scale) => number() | nil,
          optional(:max_rate_per_second) => number() | nil,
          optional(:elapsed_seconds) => number() | nil
        }

  @type bucket_point :: %{
          bucket_start: integer(),
          timestamp: String.t(),
          in_bps: non_neg_integer(),
          out_bps: non_neg_integer(),
          selected_bps: non_neg_integer(),
          observed_members: pos_integer(),
          incomplete?: boolean()
        }

  @type result :: %{
          calculation_method: calculation_method(),
          commitment_bps: non_neg_integer(),
          p95_in_bps: non_neg_integer(),
          p95_out_bps: non_neg_integer(),
          p95_billable_bps: non_neg_integer(),
          avg_in_bps: non_neg_integer(),
          avg_out_bps: non_neg_integer(),
          max_in_bps: non_neg_integer(),
          max_out_bps: non_neg_integer(),
          total_in_bytes: non_neg_integer(),
          total_out_bytes: non_neg_integer(),
          overage_bps: non_neg_integer(),
          headroom_bps: non_neg_integer(),
          observed_bucket_count: non_neg_integer(),
          expected_bucket_count: non_neg_integer(),
          incomplete_bucket_count: non_neg_integer(),
          series: [bucket_point()]
        }

  @doc "Bucket width in seconds (5-minute aligned UTC buckets)."
  @spec bucket_seconds() :: pos_integer()
  def bucket_seconds, do: @bucket_seconds

  @doc "Lookback padding in seconds so the first in-window counter has a predecessor."
  @spec lookback_seconds() :: pos_integer()
  def lookback_seconds, do: @lookback_seconds

  @doc "Supported canonical 95th-percentile calculation methods."
  @spec valid_methods() :: [String.t()]
  def valid_methods, do: @valid_methods

  @doc "Returns true when `method` is a canonical calculation method."
  @spec valid_method?(term()) :: boolean()
  def valid_method?(method), do: method in @valid_methods

  @doc "Normalizes an indexed SNMP metric name such as `ifHCInOctets::ifindex:7` to `ifHCInOctets`."
  @spec normalize_metric_name(String.t() | term()) :: String.t()
  def normalize_metric_name(name) when is_binary(name) do
    name |> String.split("::", parts: 2) |> List.first()
  end

  def normalize_metric_name(other), do: to_string(other)

  @doc """
  Computes 3-phase current/power imbalance percentage:
  `max(|phase - mean|) / mean * 100`.
  Returns `0.0` for fewer than two numeric values or a nonpositive mean.
  """
  @spec phase_imbalance_pct([number()]) :: float()
  def phase_imbalance_pct(phase_values) when is_list(phase_values) do
    values =
      phase_values
      |> Enum.filter(&is_number/1)
      |> Enum.map(&(&1 * 1.0))

    if length(values) < 2 do
      0.0
    else
      mean = Enum.sum(values) / length(values)

      if mean <= 0.0 do
        0.0
      else
        max_dev = values |> Enum.map(&abs(&1 - mean)) |> Enum.max()
        Float.round(max_dev / mean * 100.0, 3)
      end
    end
  end

  @doc """
  Exact discrete nearest-rank 95th percentile at 1-based index `ceil(0.95 * N)`.
  Returns `0` for an empty list.
  """
  defdelegate exact_p95(values), to: Buckets

  @doc """
  Derives per-second rate from two consecutive cumulative counter observations
  using elapsed time, counter width, wrap plausibility, and reset suppression.
  Returns `nil` on counter reset, reset anchor discontinuity, or invalid elapsed duration.
  """
  defdelegate counter_rate(current, previous, elapsed_seconds, opts \\ []), to: CounterRate

  @doc """
  Computes exact 95th-percentile billing totals over port samples.

  Supports pre-computed rates (`:in_bps`/`:out_bps`), delta octets
  (`:in_octets_delta`/`:out_octets_delta`), and cumulative counters
  (`:in_octets`/`:out_octets` with elapsed time and wrap/reset handling).
  Inbound and outbound samples are averaged independently so opposite-direction
  rows never inject artificial zeros.
  """
  defdelegate compute(samples, opts \\ []), to: Buckets

  @doc """
  Computes per-link (including per-link time series for stacked charts) and
  combined `Now`, `Avg`, `Max`, `95th`, and `Total` summary metrics for a
  backbone capacity group.
  """
  defdelegate aggregate_backbone(samples, opts \\ []), to: Backbone

  @doc """
  Generates the canonical CNPG SQL statement computing exact discrete
  nearest-rank 95th percentile (`percentile_disc(0.95)`) over
  `platform.timeseries_metrics`. A nonempty `:member_ports` list supplies
  members inline. Otherwise the query reads active members from
  `platform.billing_port_members`.

  The query binds the following parameters.

    * `$1` - lookback start (`period_start - 15 minutes`)
    * `$2` - `period_start`
    * `$3` - `period_end`
    * `$4` - `billing_account_id` (UUID), only when reading stored members
  """
  defdelegate cnpg_percentile_sql(method \\ "max_in_out_5m", opts \\ []), to: SQL

  @doc """
  Generates the companion CNPG SQL returning per-bucket per-port mean rates
  using the exact same counter-rate CTE as `cnpg_percentile_sql/2`.
  """
  defdelegate cnpg_port_bucket_series_sql(opts \\ []), to: SQL

  @doc """
  Generates the canonical StarRocks SQL statement computing exact discrete
  nearest-rank 95th percentile using `ROW_NUMBER()` at `CEIL(0.95 * bucket_n)`
  over the selected member ports.

  The query accepts the following options.

    * `:table` - StarRocks table name (default `StarRocksEnv.table("timeseries_metrics")`)
    * `:member_ports` - list of `%{device_uid: _, interface_uid: _, if_index: _}` maps
    * `:lookback_start` - ISO UTC string or `DateTime.t()`
    * `:period_start` - ISO UTC string or `DateTime.t()`
    * `:period_end` - ISO UTC string or `DateTime.t()`
  """
  defdelegate starrocks_percentile_sql(method \\ "max_in_out_5m", opts \\ []), to: SQL

  @doc """
  Generates the companion StarRocks SQL returning per-bucket per-port mean rates
  using the exact same counter-rate CTE as `starrocks_percentile_sql/2`.
  """
  defdelegate starrocks_port_bucket_series_sql(opts \\ []), to: SQL
end
