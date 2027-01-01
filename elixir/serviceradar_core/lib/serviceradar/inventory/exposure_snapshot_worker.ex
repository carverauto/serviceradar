defmodule ServiceRadar.Inventory.ExposureSnapshotWorker do
  @moduledoc """
  Publishes one bounded generation from one finite, read-only MVCC snapshot.

  Engine only: no Oban interface of its own. The singleton
  `ExposureSnapshotPublisherWorker` drives the loop and owns scope rows through
  `publish_scope/2`, which maps every outcome to loop control flow. `perform/1`
  keeps the original direct-drive contract (synchronous publish or snooze) for
  repair tooling and the broker-driven boundary tests.
  """

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.EventWriter.ExposureRecovery
  alias ServiceRadar.EventWriter.ExposureSnapshotEnvelope, as: Envelope
  alias ServiceRadar.Inventory.ExposurePublicationPrepareWorker
  alias ServiceRadar.Inventory.ExposureSnapshotScopes, as: Scopes
  alias ServiceRadar.Inventory.ExposureSnapshotState, as: State
  alias ServiceRadar.Inventory.ExposureTransitionRelay
  alias ServiceRadar.Repo.DirectSession

  @lock_namespace 74_526
  @page_size 500

  @doc """
  Runs a snapshot job. There are two entries, told apart by the job id.

  Queue entry: a legacy row executed from the Oban queue (integer job id)
  never publishes and never snoozes. When its scope row exists the scopes
  table already owns the demand, so the row completes immediately; when
  absent the scope is adopted `pending` and the publisher ensured. A row
  without `device_ord` names the fleet-wide scope and adopts the same way; a
  row naming an invalid scope cancels. Nothing enqueues these rows anymore; this clause only
  terminates strays that outlived the migration (for example rows inserted
  by previous pods during the rollout after the migration ran).
  """
  def perform(%Oban.Job{id: id, args: args}) when is_integer(id) do
    case args["device_ord"] do
      scope when is_nil(scope) or (is_integer(scope) and scope >= 1) ->
        Scopes.adopt_legacy(scope)

      _ ->
        {:cancel, :superseded}
    end
  end

  # Direct-drive entry: publishes one scope synchronously, or snoozes exactly as
  # the old per-scope Oban job did. Prefer `publish_scope/2` for loop control.
  # Only direct calls (no job id: repair tooling and boundary tests) use this
  # contract; queued rows are adopted and discarded by the clause above.
  def perform(%Oban.Job{args: args}) do
    scope = args["device_ord"]

    DirectSession.run(fn session ->
      try do
        case publish_scope(session, scope) do
          {:ok, _generation_id} ->
            :ok

          {:defer, :preparing} ->
            %{} |> ExposurePublicationPrepareWorker.new() |> Oban.insert()
            {:snooze, 30}

          {:defer, :wait} ->
            {:snooze, 5}

          {:error, :exposure_snapshot_lock_held} ->
            {:snooze, 5}

          {:error, :invalid_exposure_snapshot_scope} ->
            {:cancel, :invalid_exposure_snapshot_scope}

          {:error, reason} ->
            {:error, reason}
        end
      after
        release_session_lock(session)
      end
    end)
  end

  defp release_session_lock(session) do
    Postgrex.query(session, "SELECT pg_advisory_unlock_all()", [])
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def timeout(%Oban.Job{} = job), do: Oban.Worker.timeout(job)

  @doc false
  def backoff(%Oban.Job{} = job), do: Oban.Worker.backoff(job)

  @doc """
  Publishes one scope's generation on a lock-holding session.

  Returns `{:ok, generation_id}` when the generation published, `{:defer, :preparing}`
  when source preparation must run first, `{:defer, :wait}` when another generation
  owns the serial pipeline or downstream lanes are unsettled, and `{:error, reason}`
  otherwise. Never snoozes: the caller decides what each outcome means.
  """
  def publish_scope(session, scope) do
    cond do
      not Destination.enabled?() ->
        {:error, :starrocks_required}

      not is_nil(scope) and not (is_integer(scope) and scope in 1..4_294_967_295) ->
        {:error, :invalid_exposure_snapshot_scope}

      true ->
        coordinate(session, scope)
    end
  end

  defp coordinate(session, scope) do
    case Postgrex.query!(session, "SELECT pg_try_advisory_lock($1, 0)", [@lock_namespace]).rows do
      [[false]] ->
        {:error, :exposure_snapshot_lock_held}

      [[true]] ->
        case State.active() do
          {:ok, %{"status" => "publishing"} = old} ->
            # Acquiring the session lock proves that reader is gone. Its cursor
            # can never be used with the new transaction's snapshot. The abort
            # is synchronous, so the scope proceeds instead of waiting a tick.
            with {:ok, :ok} <- State.abort(old["id"], old["owner"], :reader_lost),
                 :none <- active_or_wait() do
              publish(session, scope)
            else
              {:ok, _} -> {:defer, :wait}
              {:error, reason} -> {:error, reason}
            end

          {:ok, _generation} ->
            {:defer, :wait}

          :none ->
            if State.unsettled?(), do: {:defer, :wait}, else: publish(session, scope)
        end
    end
  end

  defp active_or_wait do
    case State.active() do
      :none -> :none
      {:ok, _} -> {:ok, :wait}
    end
  end

  defp publish(session, scope) do
    timeout = Application.get_env(:serviceradar_core, :exposure_snapshot_timeout_ms, 300_000)
    timeout = min(max(timeout, 1_000), 900_000)
    deadline = System.system_time(:millisecond) + timeout
    owner = Ash.UUIDv7.generate()

    with :ok <- ExposureRecovery.ensure_stream() do
      # Set defaults before BEGIN: pg_current_snapshot is the first statement
      # inside the read-only transaction, and the transaction connection cannot
      # reconnect and silently resume under a different view.
      Postgrex.query!(
        session,
        "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY",
        []
      )

      Postgrex.query!(session, "SELECT set_config('statement_timeout', $1, false)", [
        to_string(timeout)
      ])

      try do
        case Postgrex.transaction(
               session,
               fn reader ->
                 [[snapshot]] =
                   Postgrex.query!(reader, "SELECT pg_current_snapshot()::text", []).rows

                 with :ok <- prerequisites(reader, scope),
                      {:ok, generation} <- State.create(scope, snapshot, owner, deadline),
                      :ok <- start(generation),
                      :ok <- publish_source(reader, generation, "dimensions", nil),
                      :ok <- await(generation, &(&1["pending"] == %{})),
                      {:ok, :ok} <- State.phase(generation["id"], owner, "lifecycle"),
                      :ok <- publish_source(reader, generation, "lifecycle", nil),
                      :ok <- await(generation, &(&1["pending"] == %{})),
                      {:ok, :ok} <- State.phase(generation["id"], owner, "facts"),
                      :ok <- publish_source(reader, generation, "assessments", nil),
                      :ok <- publish_source(reader, generation, "watermarks", nil),
                      :ok <- await(generation, &(&1["pending"] == %{})),
                      {:ok, latest} <- State.get(generation["id"]),
                      :ok <- alive(reader, generation),
                      {:ok, completed} <-
                        State.end_manifest(generation["id"], owner, latest["receipts"]) do
                   completed
                 else
                   {:error, reason} -> Postgrex.rollback(reader, reason)
                 end
               end,
               timeout: timeout
             ) do
          {:ok, generation} ->
            with :ok <- publish_end(generation), do: {:ok, generation["id"]}

          {:error, :exposure_snapshot_preparation_required} ->
            {:defer, :preparing}

          {:error, reason} ->
            {:error, reason}
        end
      after
        case State.active() do
          {:ok, %{"status" => "publishing", "owner" => ^owner} = generation} ->
            State.abort(generation["id"], owner, :reader_incomplete)

          _ ->
            :ok
        end
      end
    end
  end

  def publish_end(generation) do
    marker = generation |> marker("end") |> Map.put("manifest", generation["manifest"])

    with {:ok, body, hash} <- Envelope.encode(marker),
         {:ok, _} <-
           ExposureRecovery.retain_envelope(control_subject(generation, "end"), body, hash) do
      :ok
    end
  end

  defp start(generation) do
    marker = generation |> marker("start") |> Map.put("snapshot", generation["snapshot"])

    with {:ok, body, hash} <- Envelope.encode(marker),
         {:ok, _} <-
           ExposureRecovery.retain_envelope(control_subject(generation, "start"), body, hash) do
      await(generation, & &1["started"])
    end
  end

  defp marker(generation, kind) do
    %{
      "version" => 1,
      "generation" => generation["id"],
      "scope" => generation["scope"],
      "fence" => Envelope.digest(generation["snapshot"]),
      "kind" => kind
    }
  end

  defp control_subject(generation, kind), do: "exposure.snapshots.#{generation["id"]}.#{kind}"

  # UUID-ordered fleet reads interleave device lanes. Keep one partial
  # envelope per lane so a database page boundary does not force a receipt.
  # Leave space for the envelope header. split/5 still checks the wire size.
  @fact_bytes 511 * 1024

  defp publish_source(reader, generation, stage, cursor, buffers \\ %{}) do
    with :ok <- alive(reader, generation),
         {:ok, rows} <- source_page(reader, stage, generation["scope"], cursor) do
      case rows do
        [] ->
          publish_groups(generation, stage, flush_facts(buffers))

        _ ->
          {groups, remaining} = groups(stage, rows, buffers)

          with :ok <- publish_groups(generation, stage, groups) do
            [next, _payload] = List.last(rows)
            publish_source(reader, generation, stage, next, remaining)
          end
      end
    end
  end

  defp groups(stage, rows, buffers) when stage in ["assessments", "watermarks"] do
    pack_facts(rows, buffers)
  end

  defp groups(stage, rows, _) do
    key = if stage == "dimensions", do: & &1["dimension"], else: &device_lane/1
    {rows |> Enum.map(&List.last/1) |> Enum.group_by(key), %{}}
  end

  defp device_lane(payload) do
    bucket =
      payload["device_uid"]
      |> ExposureTransitionRelay.subject()
      |> String.split(".")
      |> List.last()

    "device-#{bucket}"
  end

  @doc false
  def pack_facts(rows, buffers) do
    {ready, rest} =
      Enum.reduce(rows, {[], buffers}, fn [_, payload], {ready, buffers} ->
        lane = device_lane(payload)
        size = byte_size(Envelope.canonical(payload)) + 1
        {records, count, bytes} = Map.get(buffers, lane, {[], 0, 0})

        {ready, batch} =
          if count > 0 and bytes + size > @fact_bytes do
            {[{lane, Enum.reverse(records)} | ready], {[payload], 1, size}}
          else
            {ready, {[payload | records], count + 1, bytes + size}}
          end

        case batch do
          {full, n, used} when n == @page_size or used >= @fact_bytes ->
            {[{lane, Enum.reverse(full)} | ready], Map.delete(buffers, lane)}

          partial ->
            {ready, Map.put(buffers, lane, partial)}
        end
      end)

    {Enum.reverse(ready), rest}
  end

  @doc false
  def flush_facts(buffers) do
    for {lane, {records, _, _}} <- buffers, do: {lane, Enum.reverse(records)}
  end

  defp publish_groups(generation, stage, groups) do
    phase = if stage in ["assessments", "watermarks"], do: "facts", else: stage

    Enum.reduce_while(groups, :ok, fn {lane, records}, :ok ->
      with :ok <- await(generation, &is_nil(&1["pending"][lane])),
           {:ok, current} <- State.get(generation["id"]),
           {:ok, pages} <-
             Envelope.split(generation, lane, current["receipts"][lane], phase, records),
           :ok <- publish_pages(generation, lane, pages) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp publish_pages(generation, lane, pages) do
    Enum.reduce_while(pages, :ok, fn {envelope, body, hash}, :ok ->
      with :ok <- await(generation, &is_nil(&1["pending"][lane])),
           {:ok, pending} <- State.reserve(generation["id"], generation["owner"], envelope, hash),
           {:ok, _position} <- ExposureRecovery.retain_envelope(pending["subject"], body, hash) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp await(generation, ready) do
    with {:ok, state} <- State.get(generation["id"]),
         :ok <- State.publishing(state, generation["owner"]) do
      if ready.(state) do
        :ok
      else
        Process.sleep(100)
        await(generation, ready)
      end
    end
  end

  defp alive(reader, generation) do
    with {:ok, state} <- State.get(generation["id"]),
         :ok <- State.publishing(state, generation["owner"]),
         {:ok, %{rows: [[true]]}} <-
           Postgrex.query(
             reader,
             """
             SELECT EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory'
               AND pid = pg_backend_pid() AND granted AND classid::bigint = $1
               AND objid = 0 AND objsubid = 2)
             """,
             [@lock_namespace]
           ) do
      :ok
    else
      _ -> {:error, :exposure_snapshot_reader_lost}
    end
  end

  @doc "Checks preparation in the caller's source view, for publication or reconciliation."
  def prerequisites(reader, scope) do
    sql = """
    SELECT EXISTS (
      SELECT 1 FROM platform.device_fleet_ordinals o
      WHERE ($1::bigint IS NULL OR o.ordinal = $1) AND (
        (o.tombstoned AND o.lifecycle_seq = 0) OR
        EXISTS (SELECT 1 FROM platform.exposure_device_refreshes r WHERE r.device_uid = o.uid))
    ) OR EXISTS (
      SELECT 1 FROM platform.endpoint_vulnerability_assessments a
      LEFT JOIN platform.device_fleet_ordinals o ON o.uid = a.device_uid
      WHERE NOT COALESCE(o.tombstoned, false) AND ($1::bigint IS NULL OR o.ordinal = $1)
        #{prerequisite_device_filter(scope, "a")}
        AND (o.ordinal IS NULL OR a.last_exposure_publication IS NULL OR
          (a.last_exposure_publication->>'device_ord')::bigint IS DISTINCT FROM o.ordinal OR
          NOT EXISTS (SELECT 1 FROM platform.exposure_dimension_state d WHERE d.kind = 'cve'
            AND d.ordinal = (a.last_exposure_publication->>'cve_ord')::bigint) OR
          NOT EXISTS (SELECT 1 FROM platform.exposure_dimension_state d WHERE d.kind = 'package'
            AND d.ordinal = (a.last_exposure_publication->>'pkgver_ord')::bigint))
    ) OR EXISTS (
      SELECT 1 FROM platform.exposure_fact_watermarks w
      LEFT JOIN platform.device_fleet_ordinals o ON o.uid = w.device_uid
      WHERE NOT COALESCE(o.tombstoned, false) AND ($1::bigint IS NULL OR o.ordinal = $1)
        #{prerequisite_device_filter(scope, "w")}
        AND (o.ordinal IS NULL OR w.payload IS NULL OR
          (w.payload->>'device_ord')::bigint IS DISTINCT FROM o.ordinal OR
          NOT EXISTS (SELECT 1 FROM platform.exposure_dimension_state d WHERE d.kind = 'cve'
            AND d.ordinal = (w.payload->>'cve_ord')::bigint) OR
          NOT EXISTS (SELECT 1 FROM platform.exposure_dimension_state d WHERE d.kind = 'package'
            AND d.ordinal = (w.payload->>'pkgver_ord')::bigint))
    )
    """

    case Postgrex.query(reader, sql, [scope]) do
      {:ok, %{rows: [[false]]}} -> :ok
      {:ok, %{rows: [[true]]}} -> {:error, :exposure_snapshot_preparation_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prerequisite_device_filter(nil, _alias), do: ""

  defp prerequisite_device_filter(_scope, table_alias) do
    # Restrict the source scan before checking publications. Filtering only the
    # joined ordinal can choose a fleet-wide assessment scan for every device.
    "AND #{table_alias}.device_uid = (SELECT uid FROM platform.device_fleet_ordinals WHERE ordinal = $1)"
  end

  @doc "Bounded source pages shared by publication and reconciliation in one source view."
  def source_page(reader, "dimensions", nil, cursor) do
    [kind, ordinal] = cursor || ["", 0]

    query(
      reader,
      """
      SELECT jsonb_build_array(d.kind, d.ordinal), d.payload FROM platform.exposure_dimension_state d
      WHERE (d.kind, d.ordinal) > ($1, $2)
      ORDER BY d.kind, d.ordinal LIMIT #{@page_size}
      """,
      [kind, ordinal]
    )
  end

  def source_page(reader, "dimensions", scope, cursor) do
    [kind, ordinal] = cursor || ["", 0]

    # Materialize the scoped keys once. A correlated EXISTS per catalogue row
    # repeatedly scans the same assessments, including all unrelated CVEs.
    query(
      reader,
      """
      WITH referenced AS MATERIALIZED (
        SELECT DISTINCT k.kind, k.ordinal
        FROM (
          SELECT a.last_exposure_publication AS payload
          FROM platform.device_fleet_ordinals o
          JOIN platform.endpoint_vulnerability_assessments a ON a.device_uid = o.uid
          WHERE o.ordinal = $3
          UNION ALL
          SELECT w.payload
          FROM platform.device_fleet_ordinals o
          JOIN platform.exposure_fact_watermarks w ON w.device_uid = o.uid
          WHERE o.ordinal = $3
        ) publications
        CROSS JOIN LATERAL (VALUES
          ('cve', (payload->>'cve_ord')::bigint),
          ('package', (payload->>'pkgver_ord')::bigint)
        ) k(kind, ordinal)
        WHERE (k.kind, k.ordinal) > ($1, $2)
      )
      SELECT jsonb_build_array(d.kind, d.ordinal), d.payload
      FROM referenced r JOIN platform.exposure_dimension_state d USING (kind, ordinal)
      ORDER BY d.kind, d.ordinal LIMIT #{@page_size}
      """,
      [kind, ordinal, scope]
    )
  end

  def source_page(reader, "lifecycle", scope, cursor) do
    query(
      reader,
      """
      SELECT ordinal, jsonb_build_object(
        'schema_version', 1, 'device_uid', uid, 'device_ord', ordinal,
        'event_type', CASE WHEN tombstoned THEN 'device_retired' ELSE 'device_restored' END,
        'state', CASE WHEN tombstoned THEN 'retired' ELSE 'live' END,
        'transition_seq', lifecycle_seq, 'device_lifecycle_seq', lifecycle_seq,
        'transition_xid', lifecycle_xid::text::numeric, 'changed_at', lifecycle_at,
        'retired_seq', retired_seq, 'retired_xid', retired_xid::text::numeric, 'retired_at', retired_at)
      FROM platform.device_fleet_ordinals WHERE ordinal > $1 AND lifecycle_seq > 0
        AND ($2::bigint IS NULL OR ordinal = $2) ORDER BY ordinal LIMIT #{@page_size}
      """,
      [cursor || 0, scope]
    )
  end

  def source_page(reader, "assessments", scope, cursor) do
    query(
      reader,
      """
      SELECT a.id::text, a.last_exposure_publication
      FROM platform.endpoint_vulnerability_assessments a
      JOIN platform.device_fleet_ordinals o ON o.uid = a.device_uid
      WHERE a.id > $1::text::uuid AND NOT o.tombstoned
        AND ($2::bigint IS NULL OR o.ordinal = $2) ORDER BY a.id LIMIT #{@page_size}
      """,
      [cursor || "00000000-0000-0000-0000-000000000000", scope]
    )
  end

  def source_page(reader, "watermarks", scope, cursor) do
    [uid, package, cve] = cursor || ["", "", ""]

    query(
      reader,
      """
      SELECT jsonb_build_array(w.device_uid, w.package_identity_key, w.cve_id), w.payload
      FROM platform.exposure_fact_watermarks w
      JOIN platform.device_fleet_ordinals o ON o.uid = w.device_uid
      WHERE (w.device_uid, w.package_identity_key, w.cve_id) > ($1, $2, $3)
        AND NOT o.tombstoned AND ($4::bigint IS NULL OR o.ordinal = $4)
      ORDER BY w.device_uid, w.package_identity_key, w.cve_id LIMIT #{@page_size}
      """,
      [uid, package, cve, scope]
    )
  end

  defp query(reader, sql, params) do
    with {:ok, %{rows: rows}} <- Postgrex.query(reader, sql, params), do: {:ok, rows}
  end
end
