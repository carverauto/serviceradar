defmodule ServiceRadarWebNGWeb.MobileQueryContract do
  @moduledoc """
  The `POST /api/query` answers of `MobileContract`: what `SRQL` makes of the rows a
  database would return, over invented rows.

  The columns come from the statement SRQL compiles, so an example always has every
  column the server sends, and a row here cannot name one that does not exist. The
  second row of each list has a value only where the server always has one.
  """

  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.Native
  alias ServiceRadarWebNGWeb.MobileQueryContract.Rows

  @device ~s("sr:00000000-0000-4000-8000-0000000000d1")
  @trace ~s("0123456789abcdef0123456789abcdef")

  # The texts are from contracts/mobile/queries.json, with the page size the apps ask for.
  @queries %{
    "devices" => {"in:devices sort:hostname:asc", 100, nil},
    "alerts" => {"in:alerts status:(pending,escalated) time:last_7d sort:triggered_at:desc,id:desc", 50, nil},
    # A full page, so this answer has a cursor for the next one.
    "logs" => {"in:logs time:last_24h sort:timestamp:desc", 2, nil},
    "events" => {"in:events time:last_24h sort:time:desc", 50, nil},
    "traces" => {"in:otel_trace_summaries time:last_24h sort:timestamp:desc", 100, nil},
    "spans" => {"in:otel_traces trace_id:#{@trace} time:last_7d sort:start_time_unix_nano:asc", 200, nil},
    "metrics" => {"in:otel_metrics time:last_24h sort:timestamp:desc", 100, nil},
    "flows" => {"in:flows time:last_1h sort:time:desc", 100, "starrocks"},
    "interfaces" => {"in:interfaces device_id:#{@device} latest:true sort:if_name:asc", 100, nil},
    "cameras" => {"in:camera_sources device_uid:#{@device} sort:display_name:asc", 20, nil},
    "series" =>
      {"in:timeseries_metrics device_id:#{@device} if_index:3 " <>
         ~s|metric_name:("ifHCInOctets","ifHCOutOctets","ifInOctets","ifOutOctets",| <>
         ~s|"network.bytes_recv","network.bytes_sent") | <>
         "time:last_24h bucket:15m agg:rate series:metric_name sort:timestamp:desc", 1200, nil}
  }

  @doc "The answer in `contracts/mobile/query_<name>.json`."
  def document(name) do
    {query, limit, mode} = Map.fetch!(@queries, name)
    # Read by the cameras only: this user may see all of them.
    options = %{"camera_scope" => :all}
    {:ok, translation} = query |> Native.translate(limit, nil, nil, mode, nil, options) |> SRQL.decode_translation()

    columns = columns(translation["sql"])
    rows = Enum.map(Rows.rows(name), &row(&1, columns))
    result = %Postgrex.Result{columns: columns, rows: rows, num_rows: length(rows)}

    {:ok, response} = translation |> Map.put("_query", query) |> SRQL.build_response(result, mode)
    response
  end

  defp row(values, columns) do
    [] = Map.keys(values) -- columns
    Enum.map(columns, &values[&1])
  end

  # The names of the outermost select list: the last word of each entry.
  defp columns(sql) do
    [_with, statement] = sql |> without_parentheses() |> String.split(~r/\bSELECT\s/, parts: 2)
    [select, _tables] = String.split(statement, ~r/\sFROM\s/, parts: 2)

    for entry <- String.split(select, ",") do
      [name] = Regex.run(~r/\w+(?=\W*\z)/, entry)
      name
    end
  end

  defp without_parentheses(sql) do
    case Regex.replace(~r/\([^()]*\)/, sql, "") do
      ^sql -> sql
      shorter -> without_parentheses(shorter)
    end
  end
end
