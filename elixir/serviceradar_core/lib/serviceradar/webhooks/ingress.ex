defmodule ServiceRadar.Webhooks.Ingress do
  @moduledoc "Authenticates signed deliveries and waits for JetStream before marking them accepted."

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Credentials.SecretBroker
  alias ServiceRadar.EventWriter.StableId
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.GitHub

  @actor SystemActor.system(:webhook_ingress)
  @budget_ms 8_000
  @publish_ms 3_000

  @doc "A monotonic deadline that keeps a GitHub response inside its ten-second timeout."
  def deadline, do: System.monotonic_time(:millisecond) + @budget_ms

  @doc "Milliseconds left before `deadline`, never negative."
  def remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  def lookup(id) do
    case Ash.get(Endpoint, id, actor: @actor) do
      {:ok, %{enabled: true, assignment_id: nil} = endpoint} -> {:ok, endpoint}
      _ -> :not_found
    end
  end

  def receive_github(endpoint, delivery, kind, signature, body, deadline \\ deadline()) do
    with :ok <- verify(endpoint, signature, body),
         {:ok, payload} <- Jason.decode(body) do
      deliver(endpoint, delivery, kind, payload, nil, deadline)
    else
      {:error, %Jason.DecodeError{}} -> :invalid
      other -> other
    end
  end

  defp verify(endpoint, signature, body) do
    case check(endpoint.credential_id, signature, body) do
      :unsigned when not is_nil(endpoint.retire_at) ->
        if DateTime.after?(endpoint.retire_at, DateTime.utc_now()),
          do: check(endpoint.retiring_id, signature, body),
          else: :unsigned

      result ->
        result
    end
  end

  defp check(id, signature, body) do
    with {:ok,
          %{
            provider: "github-webhook",
            credential_kind: :opaque,
            source_type: :internal_encrypted
          }} <-
           NetworkCredentialSecret.get_by_id(id, actor: @actor),
         {:ok, %{value: key}} <- SecretBroker.resolve_network_credential_secret(id, actor: @actor) do
      if GitHub.valid_signature?(body, signature, key), do: :ok, else: :unsigned
    else
      _ -> :unavailable
    end
  end

  # Serialize attempts by delivery. The first attempt's time is the event time
  # for events like pushes with no provider timestamp, so every retry publishes
  # the same event. Acceptance restarts the retention clock for the identity.
  # An unresolved identity may already be stored behind a lost PubAck, so it is
  # kept for 30 days and never removed by its own retry. Lock waits and the
  # PubAck share one deadline, so a stalled attempt returns :unavailable in time
  # for the sender to retry. Only verified requests get rows.
  def deliver(endpoint, delivery, kind, payload, source_time \\ nil, deadline \\ deadline()) do
    ids = [Ecto.UUID.dump!(endpoint.id), Ecto.UUID.dump!(delivery)]

    fn ->
      lock_budget!(deadline)

      Repo.query!(
        """
        DELETE FROM platform.webhook_receipts WHERE (endpoint_id, delivery_id) IN (
          SELECT endpoint_id, delivery_id FROM platform.webhook_receipts
          WHERE endpoint_id=$1
            AND NOT (delivery_id=$2 AND result IN ('pending','unavailable'))
            AND received_at < now() - CASE WHEN result IN ('pending','unavailable')
              THEN interval '30 days' ELSE interval '8 days' END
          FOR UPDATE SKIP LOCKED)
        """,
        ids
      )

      %{rows: [[state, time]]} =
        Repo.query!(
          """
          INSERT INTO platform.webhook_receipts AS r (endpoint_id,delivery_id,event_type,result,received_at)
          VALUES ($1,$2,$3,'pending',COALESCE($4::timestamp, now()::timestamp))
          ON CONFLICT (endpoint_id,delivery_id) DO UPDATE SET result = r.result
          RETURNING r.result, r.received_at
          """,
          ids ++ [kind, source_time && DateTime.to_naive(source_time)]
        )

      if state == "accepted" do
        :duplicate
      else
        received = DateTime.from_naive!(time, "Etc/UTC")

        result =
          endpoint
          |> GitHub.normalize(delivery, kind, payload, received)
          |> publish(deadline)

        Repo.query!(
          """
          UPDATE platform.webhook_receipts
          SET result=$3::text, received_at = CASE WHEN $3::text = 'accepted' THEN now()::timestamp ELSE received_at END
          WHERE endpoint_id=$1 AND delivery_id=$2
          """,
          ids ++ [Atom.to_string(result)]
        )

        if result == :ping do
          Repo.query!(
            "UPDATE platform.webhook_endpoints SET pinged_at = GREATEST(pinged_at, $2) WHERE id=$1",
            [hd(ids), DateTime.to_naive(received)]
          )
        end

        result
      end
    end
    |> transaction(remaining(deadline))
    |> case do
      {:ok, result} -> result
      {:error, :deadline} -> :unavailable
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      if timed_out?(error), do: :unavailable, else: reraise(error, __STACKTRACE__)
  end

  defp transaction(_fun, 0), do: {:error, :deadline}
  defp transaction(fun, timeout), do: Repo.transaction(fun, timeout: timeout)

  defp timed_out?(%Postgrex.Error{postgres: %{code: code}}),
    do: code in [:lock_not_available, :query_canceled]

  defp timed_out?(%DBConnection.ConnectionError{}), do: true
  defp timed_out?(_), do: false

  defp lock_budget!(deadline) do
    case remaining(deadline) do
      0 ->
        Repo.rollback(:deadline)

      ms ->
        Repo.query!("SELECT set_config('lock_timeout', $1, true)", ["#{ms}ms"])
        ms
    end
  end

  @terminal ~w(failure success)

  defp publish(
         {:ok,
          %{unmapped: %{"log_attributes" => %{"current" => "true", "outcome" => outcome}}} = event},
         deadline
       )
       when outcome in @terminal do
    attrs = event.unmapped["log_attributes"]
    key = group_key(attrs)
    # Serialize terminal transitions for this group. An offline receiver may
    # deliver yesterday's failure after today's successful deployment.
    Repo.query!(
      "INSERT INTO platform.webhook_group_times VALUES ($1,$2,'epoch') ON CONFLICT DO NOTHING",
      key
    )

    lock_budget!(deadline)

    %{rows: [[latest]]} =
      Repo.query!(
        "SELECT occurred_at FROM platform.webhook_group_times WHERE endpoint_id=$1 AND group_id=$2 FOR UPDATE",
        key
      )

    occurred = DateTime.to_naive(event.time)
    current = NaiveDateTime.after?(occurred, latest)
    event = put_in(event.unmapped["log_attributes"]["current"], to_string(current))
    result = send_event(event, deadline)

    if current and result == :accepted do
      Repo.query!(
        "UPDATE platform.webhook_group_times SET occurred_at=$3 WHERE endpoint_id=$1 AND group_id=$2",
        key ++ [occurred]
      )
    end

    result
  end

  defp publish({:ok, event}, deadline), do: send_event(event, deadline)
  defp publish(other, _deadline), do: other

  @doc """
  Advances each terminal GitHub row's group watermark from consumption and
  marks rows older than it as not current. JetStream may store an event whose
  PubAck timed out, so admission alone cannot be the watermark's only writer.
  Rows must be passed in evaluation order.
  """
  def demote_superseded(rows) do
    Enum.map(rows, fn row ->
      with %{"log_attributes" => %{"current" => "true", "outcome" => outcome} = attrs} <-
             Map.get(row, :unmapped),
           true <- outcome in @terminal and Map.get(row, :log_provider) == "github",
           %DateTime{} = time <- Map.get(row, :time),
           {:ok, _} <- Ecto.UUID.cast(attrs["endpoint_id"]),
           occurred = DateTime.to_naive(time),
           %{rows: [[%NaiveDateTime{} = latest]]} <-
             Repo.query!(
               """
               INSERT INTO platform.webhook_group_times AS g (endpoint_id,group_id,occurred_at)
               SELECT $1,$2,$3 WHERE EXISTS (SELECT 1 FROM platform.webhook_endpoints WHERE id=$1)
               ON CONFLICT (endpoint_id,group_id)
               DO UPDATE SET occurred_at = GREATEST(g.occurred_at, EXCLUDED.occurred_at)
               RETURNING g.occurred_at
               """,
               group_key(attrs) ++ [occurred]
             ),
           true <- NaiveDateTime.after?(latest, occurred) do
        put_in(row, [:unmapped, "log_attributes", "current"], "false")
      else
        _ -> row
      end
    end)
  end

  @doc false
  def group_key(attrs) do
    group = Enum.map(~w(event_type repository_id environment workflow_id head_branch), &attrs[&1])
    [Ecto.UUID.dump!(attrs["endpoint_id"]), StableId.uuid(Jason.encode!(group))]
  end

  defp send_event(event, deadline) do
    case min(remaining(deadline), @publish_ms) do
      0 ->
        :unavailable

      timeout ->
        case JetStreamPublish.publish("events.internal.webhooks.github", Jason.encode!(event),
               msg_id: event.id,
               timeout: timeout
             ) do
          :ok -> :accepted
          {:error, _} -> :unavailable
        end
    end
  end
end
