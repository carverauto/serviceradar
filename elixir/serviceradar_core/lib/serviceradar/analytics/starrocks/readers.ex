defmodule ServiceRadar.Analytics.StarRocks.Readers do
  @moduledoc """
  Picks the store a telemetry dataset is read from.

  `analytics.starrocks.enabled` is the only switch (`enabled?/0`): with the
  warehouse enabled every telemetry dataset is served from it, and without it
  from CNPG. NetFlow (`:flows`) and Horizon telemetry (`:horizon_outages`,
  `:horizon_bgp_events`, `:horizon_bgp_zombies`, `:horizon_path_hops`,
  `:horizon_isp_accountability`) are warehouse-only: they are served from the
  warehouse or not at all, so without it `mode_for/1` returns
  `{:error, :starrocks_required}` rather than CNPG rows.

  An entity only maps to a dataset when the warehouse actually holds its rows.
  Every spelling the SRQL parser accepts for such an entity must be listed:
  routing happens on the raw entity string, so a missing alias silently serves
  one spelling from the warehouse and another from CNPG.
  """

  # The compiler resolves the LAST `in:` token, case-insensitively, with quotes
  # stripped (rust/srql `parser/entity.rs`). Anything that decides where a query
  # runs -- or whether the caller may run it -- has to resolve the same token,
  # or it routes and authorizes an entity different from the one that executes.
  alias ServiceRadar.Analytics.StarRocks

  @trace_summary_entities ~w(otel_trace_summaries trace_summaries traces_summaries)

  @spec entity_for_query(String.t()) :: String.t() | nil
  def entity_for_query(query) when is_binary(query) do
    query
    |> String.trim()
    |> tokenize_query()
    |> Enum.reduce(nil, fn token, acc ->
      case String.split(token, ":", parts: 2) do
        [key, entity] when entity != "" ->
          if String.downcase(key) == "in", do: normalize_entity(entity), else: acc

        _ ->
          acc
      end
    end)
  end

  @spec query_key?(String.t(), String.t()) :: boolean()
  def query_key?(query, key) when is_binary(query) and is_binary(key) do
    query
    |> String.trim()
    |> tokenize_query()
    |> Enum.any?(fn token ->
      case String.split(token, ":", parts: 2) do
        [token_key, _value] -> token_key |> String.trim() |> String.downcase() == key
        _ -> false
      end
    end)
  end

  # Keep this boundary logic aligned with rust/srql/src/parser/tokens.rs.
  # Authorization and backend routing must inspect the same token stream as
  # the compiler, including quoted values and bracketed lists with spaces. The
  # compiler reads code points, so a quote and a combining mark after it are two
  # characters here, not one grapheme.
  defp tokenize_query(query) do
    {tokens, current, _quote, _depth, _escape} =
      query
      |> String.codepoints()
      |> Enum.reduce({[], [], nil, 0, false}, &tokenize_char/2)

    tokens
    |> push_token(current)
    |> Enum.reverse()
  end

  defp tokenize_char(char, {tokens, current, quote, depth, true}) do
    {tokens, [char | current], quote, depth, false}
  end

  defp tokenize_char("\\" = char, {tokens, current, quote, depth, false})
       when not is_nil(quote) do
    {tokens, [char | current], quote, depth, true}
  end

  defp tokenize_char(char, {tokens, current, char, depth, false}) do
    {tokens, [char | current], nil, depth, false}
  end

  defp tokenize_char(char, {tokens, current, nil, depth, false}) when char in ["\"", "'", "`"] do
    {tokens, [char | current], char, depth, false}
  end

  defp tokenize_char(char, {tokens, current, nil, depth, false}) when char in ["(", "["] do
    {tokens, [char | current], nil, depth + 1, false}
  end

  defp tokenize_char(char, {tokens, current, nil, depth, false}) when char in [")", "]"] do
    {tokens, [char | current], nil, max(depth - 1, 0), false}
  end

  defp tokenize_char(char, {tokens, current, nil, 0, false}) do
    if String.trim(char) == "" do
      {push_token(tokens, current), [], nil, 0, false}
    else
      {tokens, [char | current], nil, 0, false}
    end
  end

  defp tokenize_char(char, {tokens, current, quote, depth, false}) do
    {tokens, [char | current], quote, depth, false}
  end

  defp push_token(tokens, []), do: tokens

  defp push_token(tokens, current) do
    [current |> Enum.reverse() |> Enum.join() | tokens]
  end

  @doc """
  Whether the query reads trace summaries (`in:otel_trace_summaries` or a
  spelling the SRQL parser accepts for it), resolved as `entity_for_query/1`
  resolves the entity.
  """
  @spec trace_summary_query?(String.t()) :: boolean()
  def trace_summary_query?(query) when is_binary(query),
    do: entity_for_query(query) in @trace_summary_entities

  # Match rust/srql `unquote`: inside quotes a backslash is dropped and the
  # next character is kept, then one outer " or ' pair is removed. `parse_entity`
  # then trims any remaining quotes and lowercases. An undecoded `in:"dev\ices"`
  # would be an unknown name here and `devices` in the compiler.
  defp normalize_entity(entity) do
    entity
    |> unquote_srql()
    |> String.trim("\"")
    |> String.trim("'")
    |> String.downcase()
  end

  defp unquote_srql(raw) do
    raw = String.trim(raw)

    {out, _quote, escape, closed_by_last} =
      Enum.reduce(String.codepoints(raw), {[], nil, false, nil}, fn char,
                                                                    {out, quote, escape, _closed} ->
        cond do
          escape ->
            {[char | out], quote, false, nil}

          quote != nil and char == "\\" ->
            {out, quote, true, nil}

          quote != nil and char == quote ->
            {[char | out], nil, false, quote}

          quote != nil ->
            {[char | out], quote, false, nil}

          char in ["\"", "'", "`"] ->
            {[char | out], char, false, nil}

          true ->
            {[char | out], nil, false, nil}
        end
      end)

    out =
      out
      |> then(fn chars -> if escape, do: ["\\" | chars], else: chars end)
      |> Enum.reverse()
      |> IO.iodata_to_binary()

    opened_with =
      case raw do
        <<quote::binary-size(1), _rest::binary>> when quote in ["\"", "'"] -> quote
        _ -> nil
      end

    case {opened_with, closed_by_last} do
      {open, close} when is_binary(open) and open == close ->
        drop_outer_quotes(out)

      _ ->
        out
    end
  end

  defp drop_outer_quotes(value) do
    size = byte_size(value)

    if size >= 2 do
      binary_part(value, 1, size - 2)
    else
      value
    end
  end

  @spec dataset_for_entity(String.t()) :: atom() | nil
  def dataset_for_entity(entity) when is_binary(entity) do
    case String.downcase(entity) do
      e
      when e in ~w(flows flow network_activity attributed_flows attributed_flow flow_attributions flow_attribution) ->
        :flows

      e
      when e in ~w(timeseries_metrics timeseries snmp_metrics snmp rperf_metrics rperf netperf_metrics netperf
                   timeseries_metric_interface_hourly timeseries_metrics_interface_hourly
                   interface_timeseries_metrics_hourly interface_metrics_hourly
                   timeseries_metric_disk_hourly timeseries_metrics_disk_hourly
                   cpu_metrics cpu memory_metrics memory disk_metrics disk process_metrics processes) ->
        :metrics

      "logs" ->
        :logs

      e when e in ~w(mtr_traces mtr_hops mtr_hop_stats) ->
        :mtr

      e when e in ~w(bmp_events bmp_event bmp_routing_events) ->
        :bmp

      e when e in ~w(rum rum_beacons rum_beacon) ->
        :rum

      "horizon_outages" ->
        :horizon_outages

      "horizon_bgp" ->
        :horizon_bgp_events

      "horizon_zombies" ->
        :horizon_bgp_zombies

      "horizon_paths" ->
        :horizon_path_hops

      "horizon_isp_accountability" ->
        :horizon_isp_accountability

      e
      when e in ~w(device_availability_history device_availability_transitions
                   availability_history) ->
        :availability_history

      e when e in ~w(otel_metrics metrics otel_metric_points metric_points) ->
        :otel_metrics

      e
      when e in @trace_summary_entities or e in ~w(otel_traces traces trace_spans) ->
        :otel_traces

      e
      when e in ~w(
             events activity
             security_findings security_finding findings finding
             scan_activity scan_activities security_scans scanner_activity
             dns_activity dns_activities dns_security_activity powerdns pdns
           ) ->
        :events

      _ ->
        nil
    end
  end

  # Written to the warehouse only when it is enabled, and to CNPG only when it is
  # not, so each store's copy ends where the other's begins and the reader must
  # follow the writer:
  #
  #   * `:logs`, `:events` - `Destination.store/3`. Signal lifecycle events keep a
  #     CNPG row too, as their transition state (`AnalyticsSignals`); their history
  #     is read from the warehouse like any other event.
  #   * `:metrics` - interface counters and the other sysmon series.
  #   * `:mtr` - traces and hops.
  #   * `:otel_metrics` - samples and points (`OtelMetrics.store/3`).
  #   * `:otel_traces` - spans (`OtelTraces.store/2`), and the summaries derived in
  #     the same backend (`RefreshTraceSummariesWorker`).
  #   * `:availability_history` - `AvailabilityTransitions`.
  #   * `:bmp` - routing events (`AnalyticsSignals.store_routing_events/1`).
  #   * `:rum`, `:rum_beacons` - Boomerang beacons (`RumBeacons`).
  @switched_datasets [
    :logs,
    :events,
    :metrics,
    :mtr,
    :otel_metrics,
    :otel_traces,
    :availability_history,
    :bmp,
    :rum,
    :rum_beacons
  ]

  # No CNPG serving path. These refuse to answer without the warehouse: for flows
  # the alternative is a second, divergent set of numbers for the same question,
  # and Horizon telemetry was never written to CNPG.
  @starrocks_only [
    :flows,
    :horizon_outages,
    :horizon_bgp_events,
    :horizon_bgp_zombies,
    :horizon_path_hops,
    :horizon_isp_accountability
  ]

  @spec mode_for(atom() | String.t() | nil) ::
          String.t() | {:error, :starrocks_required} | nil
  def mode_for(nil), do: nil

  def mode_for(entity) when is_binary(entity), do: mode_for(dataset_for_entity(entity))

  def mode_for(dataset) when dataset in @switched_datasets do
    if enabled?(), do: "starrocks"
  end

  def mode_for(dataset) when dataset in @starrocks_only do
    if enabled?(), do: "starrocks", else: {:error, :starrocks_required}
  end

  def mode_for(dataset) when is_atom(dataset), do: nil

  @spec backend(atom() | String.t() | nil) ::
          :starrocks | :cnpg | {:error, :starrocks_required}
  def backend(dataset) do
    case mode_for(dataset) do
      "starrocks" -> :starrocks
      {:error, _reason} = error -> error
      _ -> :cnpg
    end
  end

  @spec fetch(atom() | String.t() | nil, %{cnpg: (-> result), starrocks: (-> result)}) ::
          result | {:error, :starrocks_required}
        when result: term()
  def fetch(dataset, %{cnpg: cnpg, starrocks: starrocks})
      when is_function(cnpg, 0) and is_function(starrocks, 0) do
    case backend(dataset) do
      :starrocks -> starrocks.()
      :cnpg -> cnpg.()
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Whether the warehouse is this installation's telemetry backend
  (`analytics.starrocks.enabled`).

  Exactly one backend is active. A reader with a warehouse implementation
  that keys on this flag reads the warehouse when it is true and CNPG when it
  is false, never both: with the warehouse enabled the CNPG telemetry tables
  stop receiving rows, so a CNPG read would serve history that ends at the
  moment the warehouse was turned on.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    :serviceradar_core
    |> Application.get_env(StarRocks, [])
    |> Keyword.get(:enabled, false) == true
  end
end
