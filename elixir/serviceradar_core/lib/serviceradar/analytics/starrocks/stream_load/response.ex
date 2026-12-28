defmodule ServiceRadar.Analytics.StarRocks.StreamLoad.Response do
  @moduledoc false

  alias ServiceRadar.Analytics.StarRocks.StreamLoad.Request
  alias ServiceRadar.Analytics.StarRocks.StreamLoad.Transport

  require Logger

  @success_status "Success"
  # Follower → leader redirects on the FE state API; a small bound keeps a
  # redirect loop from eating the reconcile budget.
  @max_state_redirects 3

  # A label whose transaction is still running is polled, not reloaded: first
  # after 200 ms, then doubling to at most 2 s, until it commits, aborts or the
  # load budget runs out.
  @in_flight_states ["PREPARE", "PREPARED"]
  @in_flight_poll_ms 200
  @in_flight_poll_max_ms 2_000

  def interpret_load(body, label, expected_count, opts) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, payload} -> interpret_load(payload, label, expected_count, opts)
      {:error, _} -> {:error, {:invalid_load_json, label}}
    end
  end

  def interpret_load(%{"Status" => @success_status} = payload, label, expected_count, _opts) do
    loaded = int_field(payload, "NumberLoadedRows")
    filtered = int_field(payload, "NumberFilteredRows")

    cond do
      filtered > 0 -> {:quarantine, {:filtered_rows, filtered, label}}
      loaded != expected_count -> {:error, {:row_count_mismatch, loaded, expected_count, label}}
      true -> {:ok, %{label: label, loaded: loaded}}
    end
  end

  def interpret_load(%{"Status" => status}, label, expected_count, opts)
      when status in ["Publish Timeout", "Label Already Exists", "LABEL_ALREADY_EXISTS"] do
    reconcile_or_retry(
      label,
      Keyword.get(opts, :table, ""),
      expected_count,
      opts,
      {:status, status}
    )
  end

  def interpret_load(%{"Message" => msg} = payload, label, expected_count, opts)
      when is_binary(msg) do
    if msg =~ "has already been used" or msg =~ "Label Already Exists" or
         msg =~ "LABEL_ALREADY_EXISTS" do
      reconcile_or_retry(
        label,
        Keyword.get(opts, :table, ""),
        expected_count,
        opts,
        {:status, Map.get(payload, "Status")}
      )
    else
      {:error, {:load_status, Map.get(payload, "Status"), msg, label}}
    end
  end

  def interpret_load(%{"Status" => status} = payload, label, _expected_count, _opts) do
    {:error, {:load_status, status, Map.get(payload, "Message"), label}}
  end

  def interpret_load(_payload, label, _expected_count, _opts) do
    {:error, {:invalid_load_json, label}}
  end

  # The caller's `opts[:http_timeout]` is already capped at what is left of the
  # load budget, so the whole reconcile, including any wait below, ends inside
  # that budget and therefore inside the JetStream ACK wait.
  #
  # `trigger` records why reconciliation started (the load's own status or an
  # HTTP timeout) so an unresolved outcome can be logged with both that cause
  # and the state API's actual answer.
  def reconcile_or_retry(label, table, expected_count, opts, trigger) do
    deadline = System.monotonic_time(:millisecond) + Request.http_timeout(opts)

    opts
    |> Keyword.put(:reconcile_trigger, trigger)
    |> then(&await_label(label, table, expected_count, &1, deadline, @in_flight_poll_ms))
  end

  defp await_label(label, table, expected_count, opts, deadline, delay) do
    case label_state(
           label,
           Keyword.put(opts, :http_timeout, max(Transport.remaining(deadline), 1))
         ) do
      # `get_load_state` answers with the label's transaction state, and
      # carries no row counts. COMMITTED is already durable and becomes
      # VISIBLE on its own; the label is a content hash of this batch, so a
      # committed transaction under it holds these rows.
      {:ok, state} when state in ["COMMITTED", "VISIBLE"] ->
        {:ok, %{label: label, loaded: expected_count, reconciled: true}}

      {:ok, "ABORTED"} ->
        {:error, {:label_aborted, label}}

      # The label's transaction is still running: under this caller after a
      # lost response, or under another loader of the same batch that won the
      # label. A second load would only collide with it again, and its outcome
      # is this batch's outcome, so wait for it instead of failing while it is
      # still in flight. The wait ends with the load budget.
      {:ok, state} when state in @in_flight_states ->
        if Transport.remaining(deadline) > delay do
          Process.sleep(delay)

          await_label(
            label,
            table,
            expected_count,
            opts,
            deadline,
            min(delay * 2, @in_flight_poll_max_ms)
          )
        else
          {:error, {:unresolved_label, label, table}}
        end

      # UNKNOWN, or no answer: not persistence; the caller's retry path decides.
      answer ->
        Logger.warning(
          "StarRocks Stream Load label unresolved: table=#{table} label=#{label} trigger=#{inspect(opts[:reconcile_trigger])} state_answer=#{inspect(answer, limit: 20, printable_limit: 200)}"
        )

        {:error, {:unresolved_label, label, table}}
    end
  end

  defp label_state(label, opts) do
    http = Keyword.get(opts, :http, &Transport.default_http/1)
    config = Keyword.get(opts, :config, %{})

    with {:ok, %{status: status, body: body}} when status in 200..299 <-
           state_with_redirects(
             http,
             Request.state_request(config, label, opts),
             config,
             @max_state_redirects
           ),
         {:ok, %{"state" => state}} when is_binary(state) <- Jason.decode(body) do
      {:ok, state}
    else
      {:ok, %{status: status, body: body}} -> {:error, {:http_status, status, body}}
      {:ok, decoded} -> {:error, {:no_state, decoded}}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  # `get_load_state` answers from the FE leader; a follower (the ClusterIP
  # can route anywhere) replies 307 with the leader's Location. The load path
  # follows the same class of redirect (`load_once/3`), so reconcile must too:
  # an unfollowed 307 used to surface as {:unresolved_label, _, _} even though
  # the label's transaction was VISIBLE on the leader, which JetStream then
  # redelivered forever under the same already-used label (#5387).
  #
  # A redirect is followed only onto the cluster's own FE port: the request
  # carries `config`, and the HTTP layer re-applies Basic auth from it on every
  # hop, so credentials must never be steered somewhere other than an FE. A
  # redirect anywhere else is left unanswered and maps to the unresolved path.
  defp state_with_redirects(http, request, config, redirects) do
    case http.(request) do
      {:ok, %{status: status} = resp} when status in [301, 302, 307, 308] and redirects > 0 ->
        case redirect_on_fe_port?(request, resp, config) do
          {:ok, target} ->
            state_with_redirects(http, %{request | url: target}, config, redirects - 1)

          :error ->
            {:ok, resp}
        end

      other ->
        other
    end
  end

  defp redirect_on_fe_port?(request, resp, config) do
    with location when is_binary(location) <- location_header(resp),
         target = URI.merge(URI.parse(request.url), location),
         fe = URI.parse(Map.get(config, :fe_http, "http://127.0.0.1:8030")),
         true <- target.port == fe.port do
      {:ok, URI.to_string(target)}
    else
      _ -> :error
    end
  end

  # Deterministic per attempt: a given aborted label always retries as the
  # same suffixed label, so the retry itself stays idempotent under redelivery.
  defp retry_label(label, attempt), do: "#{label}-a#{attempt}"

  def context_with_retry_label(context, attempt) do
    new_label = retry_label(context.opts[:label], attempt)

    %{
      context
      | opts: Keyword.put(context.opts, :label, new_label),
        request: replace_label_header(context.request, new_label)
    }
  end

  defp replace_label_header(request, label) do
    headers =
      Enum.map(request.headers, fn
        {"label", _} -> {"label", label}
        other -> other
      end)

    %{request | headers: headers}
  end

  def maybe_override_url(request, nil), do: request
  def maybe_override_url(request, url) when is_binary(url), do: %{request | url: url}

  def location_header(%{headers: headers}) when is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} ->
        if String.downcase(to_string(key)) == "location", do: to_string(value)

      _ ->
        nil
    end)
  end

  def location_header(_resp), do: nil

  defp int_field(payload, key) do
    case Map.get(payload, key) do
      value when is_integer(value) -> value
      value when is_binary(value) -> String.to_integer(value)
      _ -> 0
    end
  end
end
