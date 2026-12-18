defmodule ServiceRadar.Inventory.ExposureRecoveryWorker do
  @moduledoc """
  Adopts queued exposure work and rotates a bounded page of snapshot waits.
  The oldest due time and ordinal form a durable cursor. A wake is only a
  hint: the device worker owns the wait until it verifies the new state.
  """
  use Oban.Worker,
    queue: :exposure_preparation,
    unique: [period: :infinity, fields: [:worker], states: :incomplete]

  alias ServiceRadar.Inventory.ExposureReconciliationWorker
  alias ServiceRadar.Inventory.ExposureSnapshotPublisherWorker
  alias ServiceRadar.Inventory.ExposureSnapshotScopes
  alias ServiceRadar.Repo

  @routes [
    {"ServiceRadar.Inventory.ExposurePublicationPrepareWorker", "exposure_preparation"},
    {"ServiceRadar.Inventory.ExposureSnapshotPublisherWorker", "exposure_publication"},
    {"ServiceRadar.Inventory.ExposureReconciliationWorker", "exposure_reconciliation"}
  ]

  def isolated?, do: System.get_env("EXPOSURE_RECOVERY_MODE") == "isolated"
  def queue(target), do: if(isolated?(), do: target, else: :maintenance)

  @impl Oban.Worker
  def perform(_job) do
    if isolated?(), do: handoff(:forward)
    :ok
  end

  @doc "Run one bounded pass. Reverse only after quiescing all isolated writers."
  def handoff(direction) when direction in [:forward, :reverse] do
    if isolated?() != (direction == :forward), do: raise(ArgumentError, "wrong recovery mode")

    moved =
      Enum.map(@routes, fn {worker, queue} ->
        {src, dst} =
          if direction == :forward, do: {"maintenance", queue}, else: {queue, "maintenance"}

        Repo.query!(
          """
          WITH batch AS (
            SELECT id FROM platform.oban_jobs
            WHERE worker=$1 AND queue=$2 AND state IN ('available','scheduled','retryable')
            ORDER BY id LIMIT 1000 FOR UPDATE SKIP LOCKED
          )
          UPDATE platform.oban_jobs j SET queue=$3 FROM batch WHERE j.id=batch.id
          """,
          [worker, src, dst]
        ).num_rows
      end)

    %{moved: Enum.sum(moved), inspected: sweep(direction)}
  end

  # Read the same token in the comparison snapshot and at wake time. Exclude
  # publisher heartbeat updates: only new coverage or recovery state matters.
  @version """
  SELECT jsonb_build_array(
    (SELECT jsonb_build_array(o.lifecycle_seq, o.tombstoned, count(a.id), max(a.last_transition_seq))
     FROM platform.device_fleet_ordinals o
     LEFT JOIN platform.endpoint_vulnerability_assessments a ON a.device_uid=o.uid
     WHERE o.ordinal=$1 GROUP BY o.lifecycle_seq,o.tombstoned),
    max(g.id) FILTER (WHERE g.status='complete'),
    max(g.id) FILTER (WHERE g.status='aborted'),
    count(*) FILTER (WHERE g.status NOT IN ('complete','aborted')),
    count(*) FILTER (WHERE g.control->'pending'<>'{}'::jsonb OR jsonb_array_length(g.control->'repairs')>0)
  ) FROM platform.exposure_snapshot_generations g
  WHERE g.control->>'scope' IS NULL OR (g.control->>'scope')::bigint=$1
  """

  def version(reader, ordinal) do
    [[token]] = Postgrex.query!(reader, @version, [ordinal]).rows
    token
  end

  def park(ordinal, comparison, replacement?) do
    Repo.transaction(fn ->
      if replacement?, do: ExposureSnapshotScopes.request(ordinal)
      Oban.insert!(ExposureSnapshotPublisherWorker.new(%{}))

      Repo.query!(
        """
        INSERT INTO platform.exposure_snapshot_waits(device_ord,comparison_started_at,version)
        VALUES ($1,$2::text::timestamp,$3)
        ON CONFLICT(device_ord) DO UPDATE SET comparison_started_at=excluded.comparison_started_at,
          version=excluded.version, due_at=now()
        """,
        [
          ordinal,
          Map.fetch!(comparison, "started_at"),
          Map.fetch!(comparison, "recovery_version")
        ]
      )

      :parked
    end)
  end

  def clear(ordinal) do
    Repo.query!("DELETE FROM platform.exposure_snapshot_waits WHERE device_ord=$1", [ordinal])
    :ok
  end

  @unchanged """
  w.version = (#{String.replace(@version, "$1", "w.device_ord")})
    AND c.status='matched' AND (c.control->>'started_at')::timestamp=w.comparison_started_at
    AND c.checked_at >= now()-interval '1 day'
    AND NOT EXISTS (SELECT FROM platform.exposure_reconciliation_checks f
      WHERE f.device_ord=0 AND (f.control->>'started_at')::timestamp > w.comparison_started_at)
  """

  def held?(ordinal) do
    Repo.query!(
      """
      SELECT 1 FROM platform.exposure_snapshot_waits w
      JOIN platform.exposure_reconciliation_checks c USING (device_ord)
      WHERE w.device_ord=$1 AND #{@unchanged}
      """,
      [ordinal]
    ).rows == [[1]]
  end

  defp sweep(direction) do
    # Rotate before enqueue. Conflicts and crashes leave the durable wait
    # eligible for a later pass. Check the whole page in one round trip.
    rows =
      Repo.query!(
        """
        WITH page AS (
          SELECT device_ord FROM platform.exposure_snapshot_waits
          WHERE due_at<=now() OR $1 ORDER BY due_at,device_ord LIMIT 500 FOR UPDATE SKIP LOCKED
        ), rotated AS (
          UPDATE platform.exposure_snapshot_waits w SET due_at=now()+interval '2 minutes'
          FROM page WHERE page.device_ord=w.device_ord RETURNING w.*
        )
        SELECT w.device_ord, CASE WHEN $1 THEN false ELSE (#{@unchanged}) END
        FROM rotated w JOIN platform.exposure_reconciliation_checks c USING (device_ord)
        """,
        [direction == :reverse]
      ).rows

    Enum.each(rows, fn [ord, held] ->
      if held != true do
        {:ok, _} =
          Repo.transaction(fn ->
            job = Oban.insert!(ExposureReconciliationWorker.new(%{"device_ord" => ord}))
            if direction == :reverse and not job.conflict? and is_integer(job.id), do: clear(ord)
          end)
      end
    end)

    length(rows)
  end
end
