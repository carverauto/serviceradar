defmodule ServiceRadar.NATS.DurablePublish do
  @moduledoc """
  Publishes internally produced telemetry to JetStream without losing it when
  NATS is unavailable.

  `publish/3` sends through `ServiceRadar.NATS.JetStreamPublish`, which waits
  for the stream's PubAck. When that fails, the message is stored as a
  `ServiceRadar.NATS.DurablePublishWorker` job in CNPG and retried until a
  stream acknowledges it. `msg_id` is the `Nats-Msg-Id`, so a stream
  deduplicates a publish the worker repeats, and every consumer of these
  subjects stores idempotently on the same id.

  `:on_published` names work that must run exactly once, after the message is
  durable in JetStream: for an internal OCSF event, its northbound handlers.
  It runs here after a direct PubAck, or in the worker after its own; never
  both, and never before the message is stored.

  ## Inside a database transaction: an outbox

  A producer that publishes from inside a transaction (an Ash action's
  after_action hook, a processor's `Repo.transaction`) must not announce a
  change that may still roll back. There the message is only stored as the
  retry job, in the same transaction: it commits or rolls back with the
  caller, and the worker publishes it after commit.

  A body need not be text: one that is not valid UTF-8, or holds a NUL byte (an encoded
  protobuf `MetricBatch`), is stored in the retry job base64-encoded.
  """

  alias ServiceRadar.NATS.DurablePublishWorker
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport

  require Logger

  @type on_published :: :northbound_handlers | nil

  @doc """
  Publishes `body` to `subject`.

  Returns `:ok` once a stream stored it, `{:ok, :enqueued}` when the publish
  failed and the durable retry job was stored, or `{:error, reason}` when
  neither the publish nor the retry job could be stored.

  With the default transaction check, a disabled or unstarted `ServiceRadar.Repo`
  returns `{:error, :repo_unavailable}` before attempting publication. The default
  retry-job insert also requires an enabled, running repo; if it is unavailable,
  enqueueing returns `{:error, {:publish_and_enqueue_failed, :repo_unavailable}}`.

  Options:

    * `:msg_id` (required) - the message's stable identity
    * `:on_published` - `:northbound_handlers` to run an OCSF event's handlers
      once the message is durable
    * `:publish` - replaces `JetStreamPublish.publish/3` (tests)
    * `:in_transaction?` - replaces `ServiceRadar.Repo.in_transaction?/0` (tests)
    * `:enqueue` - replaces the retry-job insert (tests)
    * `:after_publish` - replaces the `:on_published` runner (tests)
  """
  @spec publish(String.t(), binary(), keyword()) :: :ok | {:ok, :enqueued} | {:error, term()}
  def publish(subject, body, opts) when is_binary(subject) and is_binary(body) do
    msg_id = Keyword.fetch!(opts, :msg_id)
    on_published = Keyword.get(opts, :on_published)

    case in_transaction(opts) do
      {:ok, true} ->
        enqueue_retry(subject, body, msg_id, on_published, opts)

      {:ok, false} ->
        publish_now(subject, body, msg_id, on_published, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp in_transaction(opts) do
    case Keyword.fetch(opts, :in_transaction?) do
      {:ok, fun} when is_function(fun, 0) ->
        {:ok, fun.()}

      :error ->
        if core_repo_enabled?() do
          {:ok, Repo.in_transaction?()}
        else
          {:error, :repo_unavailable}
        end
    end
  end

  defp publish_now(subject, body, msg_id, on_published, opts) do
    publisher = publisher()
    publish = Keyword.get(opts, :publish, &publisher.publish/3)

    case publish.(subject, body, msg_id: msg_id) do
      :ok ->
        after_publish(opts).(on_published, body)
        :ok

      {:error, reason} ->
        log_publish_fallback(reason,
          subject: subject,
          msg_id: msg_id,
          reason: inspect(reason)
        )

        enqueue_retry(subject, body, msg_id, on_published, opts)
    end
  end

  # The fallback is lossless. A PubAck timeout is what a JetStream stall or
  # leader election produces, and it clears on its own, so it logs at info.
  # A 409 / err_code 10158 ("duplicate message id is in process") means
  # JetStream is already processing a concurrent publish with the same msg_id;
  # it resolves cleanly on retry from the durable job and also logs at info.
  # Any other reason (no stream captures the subject, a permissions violation, a
  # stream API error) usually does not clear by retrying and stays a warning.
  defp log_publish_fallback(:timeout, metadata),
    do: Logger.info("JetStream publish timed out; retrying from a durable job", metadata)

  defp log_publish_fallback({:jetstream, %{"code" => 409, "err_code" => 10_158}}, metadata),
    do:
      Logger.info(
        "JetStream publish hit concurrent deduplication; retrying from a durable job",
        metadata
      )

  defp log_publish_fallback(_reason, metadata),
    do: Logger.warning("JetStream publish failed; retrying from a durable job", metadata)

  @doc """
  The module that performs the acknowledged publish: `JetStreamPublish`,
  unless `:internal_telemetry_publisher` names another module with the same
  `publish/3` contract. The test environment configures one that hands the
  message straight to the EventWriter processor for its subject.
  """
  @spec publisher() :: module()
  def publisher,
    do: Application.get_env(:serviceradar_core, :internal_telemetry_publisher, JetStreamPublish)

  @doc false
  # Runs the post-publish work for a message that is now durable in JetStream.
  @spec run_on_published(on_published() | String.t(), binary()) :: :ok
  def run_on_published(on_published, body)

  def run_on_published(nil, _body), do: :ok

  def run_on_published(on_published, body)
      when on_published in [:northbound_handlers, "northbound_handlers"] do
    case Jason.decode(body) do
      {:ok, event} ->
        ServiceRadar.Events.OcsfEventPublisher.run_northbound_handlers(event)

      {:error, reason} ->
        Logger.warning("Published event body is not JSON; handlers not run",
          reason: inspect(reason)
        )

        :ok
    end
  end

  defp after_publish(opts), do: Keyword.get(opts, :after_publish, &run_on_published/2)

  defp enqueue_retry(subject, body, msg_id, on_published, opts) do
    job =
      %{
        "subject" => subject,
        "msg_id" => msg_id,
        "on_published" => on_published && Atom.to_string(on_published)
      }
      |> Map.merge(job_body(body))
      |> DurablePublishWorker.new()

    case Keyword.get(opts, :enqueue, &default_enqueue/1).(job) do
      {:ok, _job} ->
        {:ok, :enqueued}

      {:error, reason} ->
        Logger.error(
          "Internal telemetry lost: it could be neither published nor queued for publish",
          subject: subject,
          msg_id: msg_id,
          reason: inspect(reason)
        )

        {:error, {:publish_and_enqueue_failed, reason}}
    end
  end

  # Job args are JSON in a jsonb column, which holds a UTF-8 body without NUL as is. Any
  # other body, such as an encoded protobuf, is stored base64-encoded under its own key.
  defp job_body(body) do
    if String.valid?(body) and not String.contains?(body, <<0>>),
      do: %{"body" => body},
      else: %{"body_base64" => Base.encode64(body)}
  end

  @doc false
  # The body a retry job stored (`job_body/1`).
  @spec job_body!(map()) :: binary()
  def job_body!(%{"body_base64" => encoded}), do: Base.decode64!(encoded)
  def job_body!(%{"body" => body}), do: body

  defp default_enqueue(job) do
    if core_repo_enabled?() do
      ObanSupport.safe_insert(job)
    else
      {:error, :repo_unavailable}
    end
  end

  defp core_repo_enabled? do
    Application.get_env(:serviceradar_core, :repo_enabled, true) != false and
      is_pid(Process.whereis(Repo))
  end
end
