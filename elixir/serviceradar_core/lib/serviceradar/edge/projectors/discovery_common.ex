defmodule ServiceRadar.Edge.Projectors.DiscoveryCommon do
  @moduledoc """
  Shared pieces of the discovery projectors (mapper, netprobe, sync pages):
  the standing-grant re-check every projector performs before projecting,
  the sync-ingestion scheduling the legacy result router used, and the
  small map/timestamp helpers that rebuild the legacy JSON update payloads
  from the typed batches.
  """

  alias ServiceRadar.Edge.OutputGrants
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Inventory.SyncIngestorQueue

  @doc """
  Re-checks the record's standing grant and runs `fun` when it is current.
  A grant that is not current refuses the record; any other lookup error
  fails the batch so the record is redelivered.
  """
  @spec with_current_grant(EdgeRecordV1.t(), (String.t() -> :ok | {:error, term()})) ::
          :ok | {:refused, term()} | {:error, term()}
  def with_current_grant(%EdgeRecordV1{} = record, fun) do
    context = record.producer_context
    agent_id = context.origin_principal_id

    case OutputGrants.check_current(
           Ecto.UUID.load!(context.producer_assignment_id),
           agent_id,
           record.output_contract.contract_id,
           Ecto.UUID.load!(record.network_scope_id),
           context.authority_epoch
         ) do
      :ok -> fun.(agent_id)
      {:error, :output_grant_not_current} -> {:refused, :output_grant_not_current}
    end
  end

  @doc """
  Hands a rebuilt legacy JSON payload to the sync ingestion pipeline:
  queued with `caller_retries: true` and `await_commit: true` when async
  ingestion is enabled (bounded by `opts[:await_timeout_ms]` and
  `:sync_ingestor_await_timeout_ms`), or ingested inline otherwise.

  Waiting for durable commit ensures JetStream does not acknowledge an edge
  record until `SyncIngestorQueue` commits it. A transient queue refusal or a
  deferred resumable incomplete run (`{:deferred, :sync_run_incomplete}`,
  returned here as `{:error, :sync_run_incomplete}`) fails the record for
  transient redelivery without marking the sync run incomplete.
  """
  @spec schedule_sync_ingestion(binary(), keyword()) :: :ok | {:error, term()}
  def schedule_sync_ingestion(message, opts \\ []) do
    result =
      if Application.get_env(:serviceradar_core, :sync_ingestor_async, true) do
        enqueue_opts =
          case Keyword.get(opts, :await_timeout_ms) do
            timeout_ms when is_integer(timeout_ms) ->
              [
                caller_retries: true,
                await_commit: true,
                await_timeout_ms: bounded_await_timeout_ms(timeout_ms)
              ]

            _ ->
              [caller_retries: true, await_commit: true]
          end

        SyncIngestorQueue.enqueue(message, enqueue_opts)
      else
        SyncIngestorQueue.ingest_sync_results(message)
      end

    case result do
      :ok -> :ok
      {:ok, _} -> :ok
      {:deferred, :sync_run_incomplete} -> {:error, :sync_run_incomplete}
      {:error, reason} -> {:error, reason}
    end
  end

  defp bounded_await_timeout_ms(timeout_ms) do
    case Application.get_env(:serviceradar_core, :sync_ingestor_await_timeout_ms) do
      configured when is_integer(configured) and configured > 0 ->
        min(timeout_ms, configured)

      _ ->
        timeout_ms
    end
  end

  @doc "Encodes rebuilt update maps as the JSON array payload the legacy path sent."
  @spec encode_updates([map()]) :: binary()
  def encode_updates(updates), do: Jason.encode!(updates)

  @doc "Drops nil and empty-string values, keeping false and zero."
  @spec compact(map()) :: map()
  def compact(map) do
    Map.reject(map, fn {_key, value} -> value in [nil, ""] end)
  end

  @doc "Puts `key => value` unless the value is nil, empty, or an empty collection."
  @spec put_present(map(), String.t(), term()) :: map()
  def put_present(map, _key, value) when value in [nil, "", [], %{}], do: map
  def put_present(map, key, value), do: Map.put(map, key, value)

  @doc "Unix nanoseconds as an RFC3339 timestamp, or nil when unset."
  @spec iso8601(integer() | nil) :: String.t() | nil
  def iso8601(nanos) when is_integer(nanos) and nanos > 0 do
    nanos
    |> DateTime.from_unix!(:nanosecond)
    |> DateTime.to_iso8601()
  end

  def iso8601(_nanos), do: nil

  @doc "Unix nanoseconds as an RFC3339 timestamp truncated to one second (the sync wire form)."
  @spec iso8601_second(integer() | nil) :: String.t() | nil
  def iso8601_second(nanos) when is_integer(nanos) and nanos > 0 do
    nanos
    |> DateTime.from_unix!(:nanosecond)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  def iso8601_second(_nanos), do: nil

  @doc false
  @spec check(boolean(), term()) :: :ok | {:error, term()}
  def check(true, _reason), do: :ok
  def check(false, reason), do: {:error, reason}

  @doc false
  @spec present?(term()) :: boolean()
  def present?(value) when is_binary(value), do: String.trim(value) != ""
  def present?(_value), do: false
end
