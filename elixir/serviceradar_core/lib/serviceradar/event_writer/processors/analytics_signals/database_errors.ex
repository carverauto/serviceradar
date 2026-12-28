defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.DatabaseErrors do
  @moduledoc false

  alias ServiceRadar.Analytics.StarRocks.StreamLoad

  require Logger

  @first_statement_error_key {__MODULE__, :first_statement_error}
  @repo_query_event [:service_radar, :repo, :query]
  def handle_repo_query_telemetry(
        _event,
        _measurements,
        %{result: {:error, error}} = metadata,
        owner
      ) do
    if self() == owner do
      record_statement_error(error, metadata[:query])
    end

    :ok
  end

  def handle_repo_query_telemetry(_event, _measurements, _metadata, _owner), do: :ok

  def with_statement_error_tracking(fun) when is_function(fun, 0) do
    owner = self()
    handler_id = {__MODULE__, :statement_error_tracker, make_ref()}
    Process.delete(@first_statement_error_key)

    :telemetry.attach(
      handler_id,
      @repo_query_event,
      &__MODULE__.handle_repo_query_telemetry/4,
      owner
    )

    try do
      case fun.() do
        {:error, reason} ->
          root_error = resolve_logged_error(reason)

          if !transient_warehouse_failure?({:error, root_error}),
            do: log_batch_insert_failure(root_error)

          {:error, root_error}

        other ->
          other
      end
    rescue
      e ->
        root_error = resolve_logged_error(e)
        # Keep the frames of the exception itself; a substituted first SQL
        # error was raised elsewhere, so this stacktrace does not belong to it.
        stacktrace = if root_error == e, do: __STACKTRACE__
        log_batch_insert_failure(root_error, stacktrace)
        {:error, root_error}
    after
      :telemetry.detach(handler_id)
      Process.delete(@first_statement_error_key)
    end
  end

  def record_statement_error(error, query) do
    if not in_failed_sql_transaction?(error) and is_nil(Process.get(@first_statement_error_key)) do
      Process.put(@first_statement_error_key, attach_query(error, query))
    end

    :ok
  end

  defp attach_query(%Postgrex.Error{query: nil} = error, query)
       when is_binary(query) and query != "" do
    %{error | query: query}
  end

  defp attach_query(error, _query), do: error

  defp resolve_logged_error(error) do
    case {in_failed_sql_transaction?(error), Process.get(@first_statement_error_key)} do
      {true, first_error} when not is_nil(first_error) -> first_error
      _ -> error
    end
  end

  # A warehouse load that failed because StarRocks was unreachable, restarting
  # or saturated is redelivered with backoff until it is stored (the pipeline
  # marks it transient), so it is not an error.
  def transient_warehouse_failure?({:error, {:warehouse_load, _dataset, load_reason}}),
    do: StreamLoad.transient?(load_reason)

  def transient_warehouse_failure?(_failure), do: false

  defp log_batch_insert_failure(error, stacktrace \\ nil) do
    detail = describe_batch_failure(error, stacktrace)

    case extract_sqlstate(error) do
      nil ->
        Logger.error("Causal signals batch insert failed: #{detail}")

      sqlstate ->
        Logger.error(
          "Causal signals batch insert failed (sqlstate=#{sqlstate}): #{detail}",
          sqlstate: sqlstate
        )
    end
  end

  defp describe_batch_failure(error, nil), do: inspect(error)

  defp describe_batch_failure(error, stacktrace), do: Exception.format(:error, error, stacktrace)

  defp in_failed_sql_transaction?(error) do
    case extract_postgres_fields(error) do
      %{pg_code: "25P02"} -> true
      %{code: :in_failed_sql_transaction} -> true
      _ -> false
    end
  end

  def extract_sqlstate(error) do
    case extract_postgres_fields(error) do
      %{pg_code: pg_code} when is_binary(pg_code) and pg_code != "" ->
        pg_code

      %{code: code} when is_atom(code) and not is_nil(code) ->
        Atom.to_string(code)

      _ ->
        nil
    end
  end

  defp extract_postgres_fields(%Postgrex.Error{postgres: postgres}) when is_map(postgres),
    do: postgres

  defp extract_postgres_fields(%MatchError{term: term}), do: extract_postgres_fields(term)

  defp extract_postgres_fields({:error, reason}), do: extract_postgres_fields(reason)

  defp extract_postgres_fields({:store_unavailable, reason}), do: extract_postgres_fields(reason)

  defp extract_postgres_fields(_error), do: nil
end
