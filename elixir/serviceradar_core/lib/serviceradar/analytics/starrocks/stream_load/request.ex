defmodule ServiceRadar.Analytics.StarRocks.StreamLoad.Request do
  @moduledoc false

  # Stream Load is a synchronous commit, so the default budget is generous.
  # Callers replaying a backlog pass a shorter `:http_timeout` to bound how
  # long one pass can hold its caller.
  @default_http_timeout_ms 60_000

  def stream_load_request(config, table, label, body, opts) do
    database = Map.get(config, :database, "serviceradar")
    fe = Map.get(config, :fe_http, "http://127.0.0.1:8030")

    # The FE redirect and the BE can both answer a load from its headers alone
    # (e.g. "Label already used") without reading the body. A pooled socket
    # left with that unread body hands the next load a stale 400, so every
    # load gets its own connection.
    %{
      method: :put,
      url: "#{fe}/api/#{database}/#{table}/_stream_load",
      headers:
        [
          {"connection", "close"},
          {"expect", "100-continue"},
          {"content-type", "application/json"},
          {"format", "json"},
          {"strip_outer_array", "true"},
          {"label", label}
        ] ++ partial_update_headers(opts),
      body: body,
      config: config,
      timeout: http_timeout(opts)
    }
  end

  def http_timeout(opts), do: Keyword.get(opts, :http_timeout, @default_http_timeout_ms)

  defp partial_update_headers(opts) do
    []
    |> maybe_header("partial_update", if(Keyword.get(opts, :partial_update) == true, do: "true"))
    |> maybe_header("columns", columns_header(Keyword.get(opts, :columns)))
    |> maybe_header("merge_condition", Keyword.get(opts, :merge_condition))
  end

  defp maybe_header(headers, _name, nil), do: headers
  defp maybe_header(headers, _name, false), do: headers
  defp maybe_header(headers, name, value), do: headers ++ [{name, value}]

  defp columns_header(columns) when is_list(columns) and columns != [],
    do: Enum.join(columns, ",")

  defp columns_header(_), do: nil

  def state_request(config, label, opts) do
    database = Map.get(config, :database, "serviceradar")
    fe = Map.get(config, :fe_http, "http://127.0.0.1:8030")

    %{
      method: :get,
      url: "#{fe}/api/#{database}/get_load_state?label=#{label}",
      headers: [{"connection", "close"}],
      body: nil,
      config: config,
      timeout: http_timeout(opts)
    }
  end

  def encode_json_rows(rows), do: Jason.encode!(rows)

  def row_identity(row) when is_map(row) do
    id = ServiceRadar.Analytics.StarRocks.Identity.record_id(:flows, row)
    identity = "#{id}:#{content_fingerprint(row)}"

    case Map.get(row, "attribution_version") || Map.get(row, :attribution_version) do
      version when is_integer(version) and version > 0 -> "#{identity}:attribution:#{version}"
      _ -> identity
    end
  end

  # The label must name the row's content, not only its id. A producer that
  # replaces a row by id -- a Trivy report's event across rescans, a lifecycle
  # transition on an aligned (id, time) -- delivers the same id with new
  # content; under an id-only label StarRocks refuses the load as already
  # used and reconciliation reports the old load's success, so the new row
  # never lands (and a replace delete has already removed the old one). A
  # true redelivery encodes identical rows, so it keeps the same label and
  # still reconciles. `created_at` is excluded: encoders stamp it at encode
  # time when a row carries none, so it differs across redeliveries of the
  # same observation.
  defp content_fingerprint(row) do
    canonical =
      row
      |> Enum.reject(fn {key, _value} -> to_string(key) == "created_at" end)
      |> Map.new()
      |> canonical_term()

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(canonical))
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  # A struct is a value, not a document. An encoded row can still carry one
  # inside a JSON column, and structs need not implement Enumerable.
  defp canonical_term(%_{} = struct), do: struct

  defp canonical_term(%{} = map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), canonical_term(value)} end)
    |> Enum.sort()
  end

  defp canonical_term(list) when is_list(list), do: Enum.map(list, &canonical_term/1)
  defp canonical_term(value), do: value
end
