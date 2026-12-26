defmodule ServiceRadar.Observability.StatefulEvaluationLedger do
  @moduledoc """
  Which OCSF events have had their stateful evaluation accepted, or durably
  deferred, and their promotion callback applied.

  EventWriter records this marker only after durable evaluation acceptance (or
  deferral) and its synchronous promotion callback succeed:

      pending = StatefulEvaluationLedger.unevaluated(event_ids)
      # admitted, or deferred to the backlog; a genuine failure fails the batch
      :ok = AlertAdmissionBacklog.admit(:event, pending, record: ...)

  Callers store their records before evaluating them, so a rejection never
  costs the records themselves. An `{:overloaded, _}` or
  `:alert_evaluation_peer_not_ready` refusal is backpressure: the events are
  deferred to `ServiceRadar.EventWriter.AlertAdmissionBacklog`, recorded here
  in the same transaction, and the batch succeeds, so the refusal never
  consumes a JetStream delivery. The backlog admits them later, in order, and
  the inbox continues after any prefix it had already accepted.

  This is not a completion receipt. The alert evaluation inbox and receipts
  own ordered effects and replay safety; they deduplicate accepted occurrences
  if a process dies before recording this marker. The marker holds ids, not
  telemetry, and is pruned after three days. Completion receipts have a
  separately configured retention covering the supported source replay horizon.

  A deployment whose alert evaluation is not activated (`Rollout.mode/0` is
  `:prepared`) admits nothing, by design, and the engine answers
  `{:error, :alert_evaluation_not_activated}`. EventWriter must still store and
  acknowledge its records then: a rejection fails the batch, which is
  redelivered until its retry limit and dropped. Lifecycle transitions commit
  before admission, so that redelivery retries evaluation and does not roll the
  transition back. So the not-activated refusal is a skip, not a failure:
  nothing is recorded or promoted, and a periodic warning says alert rules are
  not evaluating.
  """

  use Ash.Resource,
    domain: ServiceRadar.Observability,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.AlertAdmissionBacklog
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  @retention_days 3
  @default_batch_size 10_000
  @default_max_batches 200
  @default_batch_timeout_ms 60_000
  @not_activated_log_interval_ms 60_000

  @delete_batch_sql """
  DELETE FROM platform.stateful_evaluation_ledger AS target
  WHERE target.ctid IN (
    SELECT candidate.ctid
    FROM platform.stateful_evaluation_ledger AS candidate
    WHERE candidate.evaluated_at < $1
    ORDER BY candidate.evaluated_at ASC
    LIMIT $2
  )
  """

  postgres do
    table "stateful_evaluation_ledger"
    repo Repo
    schema "platform"
  end

  actions do
    defaults [:read]

    create :record do
      accept [:event_id]
      upsert? true
      upsert_identity :event
      upsert_fields []
    end

    destroy :prune do
      require_atomic? false
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
  end

  attributes do
    attribute :event_id, :uuid do
      primary_key? true
      allow_nil? false
      public? true
    end

    create_timestamp :evaluated_at
  end

  identities do
    identity :event, [:event_id]
  end

  @doc """
  Evaluates the unevaluated events of `events` against stateful alert rules,
  once, then passes those same events to `after_evaluation` for the caller's
  own consequences of a first evaluation (log promotion's alerts). The engine
  is `:stateful_alert_engine` (default
  `ServiceRadar.Observability.StatefulAlertEngine`).

  The engine receives each id as UUID text. Bulk-insert rows carry it as 16
  raw bytes, and the engine copies source ids into alert metadata as JSON: its
  own text check cannot tell raw bytes that happen to be valid UTF-8 from text,
  while a 16-byte UUID is never text, so the conversion is made here.
  `after_evaluation` receives the events as given. Each event needs an `:id`
  (UUID text or raw 16 bytes).

  A retryable refusal defers the events to `AlertAdmissionBacklog`, which
  admits them later: `after_evaluation` runs before the deferral is written,
  the events are recorded in the deferral's transaction, and the call returns
  `:ok`. On any other error nothing is recorded and
  the error is returned, so the caller fails its batch and a redelivery retries
  exactly these events.
  """
  @spec evaluate_once([map()], ([map()] -> :ok | {:error, term()})) :: :ok | {:error, term()}
  def evaluate_once(events, after_evaluation \\ fn _pending -> :ok end) do
    pending_ids = events |> Enum.map(& &1.id) |> unevaluated() |> MapSet.new()

    case Enum.filter(events, &MapSet.member?(pending_ids, &1.id)) do
      [] ->
        :ok

      pending ->
        AlertAdmissionBacklog.admit(
          :event,
          Enum.map(pending, fn event -> Map.update!(event, :id, &to_uuid/1) end),
          after_admission: fn -> after_evaluation.(pending) end,
          record: fn -> record(Enum.map(pending, & &1.id)) end
        )
    end
  end

  @doc """
  Admits `events` to stateful evaluation directly, for a caller that commits
  them together with its own writes and so cannot use the ledger. A deployment
  whose alert evaluation is not activated skips them, as `evaluate_once/2` does.
  """
  @spec evaluate_events([map()]) :: :ok | {:error, term()}
  def evaluate_events(events) when is_list(events) do
    case engine().evaluate_events(events) do
      {:error, :alert_evaluation_not_activated} ->
        {:skipped, _count} = skip_not_activated(events)
        :ok

      result ->
        result
    end
  end

  @doc """
  Admits metric rows to stateful evaluation. Metric points carry no event id
  for the ledger to record, so the caller supplies a deterministic `:id` per
  point and the engine's replay check deduplicates a redelivered batch. A
  retryable refusal defers them to `AlertAdmissionBacklog`, as
  `evaluate_once/2` does, and a deployment whose alert evaluation is not
  activated skips them.
  """
  @spec evaluate_metrics([map()]) :: :ok | {:error, term()}
  def evaluate_metrics(rows) when is_list(rows), do: AlertAdmissionBacklog.admit(:metric, rows)

  @doc false
  # Only the not-activated refusal is skipped. Draining and capability failures
  # still fail the batch: they are transient states of an activated deployment.
  def skip_not_activated(events) do
    count = length(events)

    :telemetry.execute(
      [:serviceradar, :observability, :alert_evaluation, :not_activated],
      %{count: count},
      %{}
    )

    # Per EventWriter process, so a busy pipeline logs a few lines a minute.
    now = System.monotonic_time(:millisecond)
    logged_at = Process.get({__MODULE__, :not_activated_logged_at})

    if is_nil(logged_at) or now - logged_at >= @not_activated_log_interval_ms do
      Process.put({__MODULE__, :not_activated_logged_at}, now)

      Logger.warning(
        "Alert evaluation is not activated (SERVICERADAR_ALERT_EVALUATION_MODE=prepared): " <>
          "records are stored, but no alert rule evaluates them"
      )
    end

    {:skipped, count}
  end

  @doc false
  def engine do
    Application.get_env(
      :serviceradar_core,
      :stateful_alert_engine,
      ServiceRadar.Observability.StatefulAlertEngine
    )
  end

  @doc """
  The ids among `event_ids` not yet recorded, in their given order. Accepts
  UUID strings or raw 16-byte ids and returns them as given.
  """
  @spec unevaluated([binary()]) :: [binary()]
  def unevaluated([]), do: []

  def unevaluated(event_ids) when is_list(event_ids) do
    uuids = Enum.map(event_ids, &to_uuid/1)

    recorded =
      __MODULE__
      |> Ash.Query.filter(event_id in ^uuids)
      |> Ash.Query.select([:event_id])
      |> Ash.read!(actor: actor())
      |> MapSet.new(& &1.event_id)

    Enum.reject(event_ids, &MapSet.member?(recorded, to_uuid(&1)))
  end

  @doc "Records `event_ids` as evaluated. Already recorded ids are left alone."
  @spec record([binary()]) :: :ok | {:error, term()}
  def record([]), do: :ok

  def record(event_ids) when is_list(event_ids) do
    event_ids
    |> Enum.map(&%{event_id: to_uuid(&1)})
    |> Ash.bulk_create(__MODULE__, :record,
      actor: actor(),
      return_errors?: true,
      stop_on_error?: true
    )
    |> case do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  @doc "Deletes rows older than the retention window in bounded batches."
  @spec prune(DateTime.t(), keyword()) :: :ok | {:error, term()}
  def prune(now \\ DateTime.utc_now(), opts \\ []) do
    cutoff = now |> DateTime.shift(day: -@retention_days) |> DateTime.to_naive()
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)
    max_batches = Keyword.get(opts, :max_batches, @default_max_batches)
    timeout = Keyword.get(opts, :timeout, @default_batch_timeout_ms)

    case prune_batches(cutoff, batch_size, max_batches, timeout, 0, 0) do
      {:ok, deleted, batches, truncated?} ->
        if deleted > 0 do
          Logger.info("Pruned expired stateful evaluation ledger rows",
            deleted_rows: deleted,
            batches: batches,
            truncated: truncated?,
            cutoff: cutoff
          )
        end

        :ok

      {:error, error} ->
        {:error, error}
    end
  end

  defp prune_batches(_cutoff, _batch_size, max_batches, _timeout, deleted, batches)
       when batches >= max_batches do
    {:ok, deleted, batches, true}
  end

  defp prune_batches(cutoff, batch_size, max_batches, timeout, deleted, batches) do
    case SQL.query(Repo, @delete_batch_sql, [cutoff, batch_size], timeout: timeout) do
      {:ok, %{num_rows: num_rows}} ->
        total_deleted = deleted + num_rows
        total_batches = if num_rows > 0, do: batches + 1, else: batches

        if num_rows < batch_size do
          {:ok, total_deleted, total_batches, false}
        else
          prune_batches(cutoff, batch_size, max_batches, timeout, total_deleted, total_batches)
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp to_uuid(<<_::128>> = raw), do: Ecto.UUID.load!(raw)
  defp to_uuid(uuid) when is_binary(uuid), do: uuid

  defp actor, do: SystemActor.system(:stateful_evaluation_ledger)
end
