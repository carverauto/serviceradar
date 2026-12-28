defmodule ServiceRadar.Analytics.StarRocks.StreamLoad do
  @moduledoc """
  EventWriter destination for StarRocks Stream Load.

  HTTP 200 is not a successful persistence acknowledgement. The load JSON
  `Status` must be `Success`, loaded rows must match the payload, and filtered
  rows must be zero. Lost responses are reconciled by load label before ACK.

  Transient transport failures get at most three attempts, with exponential
  backoff and jitter. Retries reuse the encoded body and label, starting at the
  FE again so it can select a healthy coordinator. An uncertain commit polls
  the original label instead of issuing another load, and so does a load
  refused because its label is already used: while that label's transaction
  is still running (PREPARE or PREPARED), whether it is this caller's lost
  attempt or another loader of the same batch, the call waits for it to commit
  or abort rather than failing a load that is about to succeed. A label the FE
  has no transaction for (`UNKNOWN`, typically a load that timed out before its
  coordinator began one) persisted nothing, so the retry loads it again under
  the same label; if the first attempt starts after all, the label refuses the
  second and the reconcile above takes over.

  The whole call, that wait included, has a 90-second budget (or the caller's
  shorter `:http_timeout`), below the default JetStream ACK wait; exhaustion
  returns an error for the normal NAK path.
  """

  alias ServiceRadar.Analytics.StarRocks.LoadHealth
  alias ServiceRadar.Analytics.StarRocks.StreamLoad.Request
  alias ServiceRadar.Analytics.StarRocks.StreamLoad.Response
  alias ServiceRadar.Analytics.StarRocks.StreamLoad.Transport
  alias ServiceRadar.Otel

  require Logger

  @max_attempts 3
  @retry_budget_ms 90_000

  def persist(table, rows, opts \\ []) when is_binary(table) and is_list(rows) do
    body = Keyword.get_lazy(opts, :body, fn -> Request.encode_json_rows(rows) end)

    # A child of the caller's span (an EventWriter batch), never a root: telemetry batches
    # deliberately run without a span, and a root here would trace the storing of telemetry.
    Otel.child_span(
      "starrocks.stream_load",
      %{
        kind: :client,
        attributes: %{
          "db.system" => "starrocks",
          "db.operation.name" => "stream_load",
          "db.collection.name" => table,
          "db.operation.batch.size" => length(rows)
        }
      },
      fn ->
        ServiceRadar.Analytics.StarRocks.LoadAdmission.run(byte_size(body), fn ->
          persist_admitted(table, rows, Keyword.put(opts, :body, body))
        end)
      end,
      &load_status/1
    )
  end

  # A quarantined load stored none of its rows, so it is a failed load for the span even where
  # the caller reports it and carries on.
  defp load_status({:ok, _result}), do: :ok
  defp load_status({:quarantine, reason}), do: {:error, {:quarantine, reason}}
  defp load_status({:error, reason}), do: {:error, reason}
  defp load_status(other), do: {:error, other}

  defp persist_admitted(table, rows, opts) do
    http = Keyword.get(opts, :http, &Transport.default_http/1)
    config = Keyword.get(opts, :config, %{})
    label = Keyword.get(opts, :label) || load_label(table, rows)

    # A caller that already encoded the rows (Destination sizes loads by their
    # encoded bytes) passes the body so the rows are not encoded twice.
    body = Keyword.get_lazy(opts, :body, fn -> Request.encode_json_rows(rows) end)
    request = Request.stream_load_request(config, table, label, body, opts)
    request = Response.maybe_override_url(request, Keyword.get(opts, :url))
    opts = opts |> Keyword.put(:table, table) |> Keyword.put(:label, label)

    deadline =
      System.monotonic_time(:millisecond) +
        min(Keyword.get(opts, :http_timeout, @retry_budget_ms), @retry_budget_ms)

    retry_load(%{
      request: request,
      http: http,
      count: length(rows),
      rows: rows,
      opts: opts,
      attempt: 1,
      deadline: deadline
    })
  end

  defp retry_load(
         %{request: request, count: count, opts: opts, attempt: attempt, deadline: deadline} =
           context
       ) do
    {result, dialed} = load_once(request, context, Keyword.get(opts, :redirects, 3))

    case result do
      {:error, reason} ->
        delay = retry_delay(attempt)

        retry? =
          retryable?(reason) and attempt < @max_attempts and Transport.remaining(deadline) > delay

        uri = URI.parse(dialed.url)
        fe = URI.parse(Map.get(request.config, :fe_http, "http://127.0.0.1:8030"))

        metadata = %{
          dataset: opts[:dataset] || opts[:table],
          table: opts[:table],
          label: opts[:label],
          attempt: attempt,
          host: uri.host,
          port: uri.port,
          endpoint_role:
            if({uri.host, uri.port} == {fe.host, fe.port}, do: :fe, else: :coordinator),
          reason: reason,
          retrying: retry?
        }

        Logger.warning(
          "StarRocks Stream Load attempt failed: dataset=#{metadata.dataset} table=#{metadata.table} label=#{metadata.label} attempt=#{attempt}/#{@max_attempts} host=#{uri.host}:#{uri.port} reason=#{inspect(reason)}",
          Keyword.new(Map.put(metadata, :reason, inspect(reason))) ++ [rows: count]
        )

        :telemetry.execute(
          [:serviceradar, :starrocks, :stream_load, :failure],
          %{count: 1, rows: count, retry_delay_ms: if(retry?, do: delay, else: 0)},
          metadata
        )

        LoadHealth.report(metadata.dataset, context.rows,
          timeout: min(500, max(Transport.remaining(deadline), 1))
        )

        if retry? and Transport.remaining(deadline) > delay do
          Process.sleep(delay)

          # The aborted label persisted nothing; retry the same payload under a
          # disambiguated label instead of re-colliding with it. Every other
          # retry, an unresolved label included, loads again under the same
          # label: StarRocks refuses a label whose transaction exists, and that
          # refusal reconciles instead of loading twice.
          context =
            case reason do
              {:label_aborted, _aborted} ->
                Response.context_with_retry_label(context, attempt + 1)

              _ ->
                context
            end

          retry_load(%{context | attempt: attempt + 1})
        else
          result
        end

      _ ->
        result
    end
  end

  defp load_once(
         request,
         %{http: http, count: count, opts: opts, deadline: deadline} = context,
         redirects
       ) do
    request = %{request | timeout: min(request.timeout, max(Transport.remaining(deadline), 1))}

    case http.(request) do
      {:ok, %{status: status} = resp} when status in [301, 302, 307, 308] and redirects > 0 ->
        case Response.location_header(resp) do
          nil ->
            {{:error, {:http_status, status, opts[:label]}}, request}

          location ->
            load_once(
              %{request | url: request.url |> URI.merge(location) |> URI.to_string()},
              context,
              redirects - 1
            )
        end

      {:ok, %{status: status, body: response_body}} when status in 200..299 ->
        {Response.interpret_load(response_body, opts[:label], count, budget_opts(opts, deadline)),
         request}

      {:ok, %{status: status, body: response_body}} ->
        if is_binary(response_body) and response_body != "" do
          Logger.warning(
            "StarRocks Stream Load HTTP error response: status=#{status} table=#{opts[:table]} label=#{opts[:label]} body=#{response_body}"
          )
        end

        {{:error, {:http_status, status, opts[:label]}}, request}

      {:ok, %{status: status}} ->
        {{:error, {:http_status, status, opts[:label]}}, request}

      {:error, :timeout} ->
        {Response.reconcile_or_retry(
           opts[:label],
           opts[:table],
           count,
           budget_opts(opts, deadline),
           :http_timeout
         ), request}

      {:error, reason} ->
        if Transport.stopping_reason?(reason) do
          exit(reason)
        else
          {{:error, {reason, opts[:label]}}, request}
        end
    end
  end

  defp budget_opts(opts, deadline),
    do:
      Keyword.put(
        opts,
        :http_timeout,
        min(Request.http_timeout(opts), max(Transport.remaining(deadline), 1))
      )

  defp retry_delay(attempt) do
    base = 250 * Integer.pow(2, attempt - 1)
    base + :rand.uniform(div(base, 5))
  end

  defp retryable?({:connect_failed, _label}), do: true
  defp retryable?({{:connect_failed, _cause}, _label}), do: true
  defp retryable?({:unresolved_label, _label, _table}), do: true

  # An aborted transaction persisted nothing, so the same content can be
  # loaded again under a disambiguated label (retry_label/2) instead of
  # colliding with the aborted one forever.
  defp retryable?({:label_aborted, _label}), do: true
  defp retryable?({:http_status, status, _label}), do: status in [408, 429, 500, 502, 503, 504]

  defp retryable?({:load_status, status, msg, _label})
       when status in ["Fail", "FAIL"] and is_binary(msg),
       do: retryable_load_message?(msg)

  defp retryable?({reason, _label})
       when reason in [:closed, :econnreset, :socket_closed_remotely], do: true

  defp retryable?(_reason), do: false

  # A Fail whose message is one of these reports a node that could not be
  # reached or was going away (a compute node or Frontend restarting), not
  # anything about the rows: the transaction aborted and persisted nothing.
  @transport_fail_messages [
    "couldn't open transport for",
    "could not resolve host for client socket",
    "fail to read from socket",
    "no more data to read",
    "service is shutting down",
    "connection refused"
  ]

  # A Fail whose message is one of these reports a warehouse that has more work than it can
  # take: tablet versions or running transactions at their limit, or a shared memory budget
  # exhausted. The rows are not at fault, but the load does not retry itself: that would add
  # to the overload. The caller redelivers them later. "cuncurrent" is StarRocks' spelling.
  @overload_fail_messages [
    "too many versions",
    "current running txns on db",
    "memory limit exceeded",
    "memory of process exceed limit",
    "memory of query_pool exceed limit",
    "memory of load exceed limit",
    "memory usage exceeds the limit",
    "mem usage has exceed the limit of",
    "exceed http cuncurrent limit"
  ]

  defp retryable_load_message?(msg), do: contains_any?(msg, @transport_fail_messages)

  defp overloaded?({:load_status, status, msg, _label})
       when status in ["Fail", "FAIL"] and is_binary(msg),
       do: contains_any?(msg, @overload_fail_messages)

  defp overloaded?(_reason), do: false

  defp contains_any?(msg, fragments) do
    msg = String.downcase(msg)
    Enum.any?(fragments, &String.contains?(msg, &1))
  end

  @doc """
  Whether a failed load's reason is transient: a later delivery of the same
  rows can succeed, because the failure was the warehouse being unreachable,
  restarting or saturated rather than anything about the rows. These are the
  reasons a load retries itself, which `persist/3` has already done, the
  warehouse reporting an overload, and the load admission refusals. Every other
  reason, a data or schema rejection among them, is not.
  """
  @spec transient?(term()) :: boolean()
  def transient?(reason)
      when reason in [:load_admission_unavailable, :load_admission_full, :load_admission_timeout],
      do: true

  def transient?(reason), do: retryable?(reason) or overloaded?(reason)

  def load_label(table, rows) when is_binary(table) and is_list(rows) do
    identities =
      rows
      |> Enum.map(&Request.row_identity/1)
      |> Enum.sort()
      |> Enum.join("|")

    :sha256
    |> :crypto.hash(table <> ":" <> identities)
    |> Base.encode16(case: :lower)
    |> then(&("sr-" <> String.slice(&1, 0, 32)))
  end
end
