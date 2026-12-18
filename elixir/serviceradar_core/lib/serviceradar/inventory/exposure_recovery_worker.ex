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

  @settlement """
  SELECT max(g.id) FILTER (WHERE g.status='complete') AS complete,
    max(g.id) FILTER (WHERE g.status='aborted') AS aborted,
    COALESCE(array_agg(g.id) FILTER (WHERE g.status='aborted'
      AND jsonb_array_length(g.control->'repairs')>0), '{}') AS repairing
  """

  # Read the same token in the comparison snapshot and at wake time. The source
  # part digests every input the device comparison reads. The settlement part
  # changes only when a generation settles or an aborted repair set drains, not
  # while a publisher records and clears individual pages.
  defp versions(ordinals) do
    """
    SELECT t.ord AS device_ord, jsonb_build_array(
      (SELECT jsonb_build_array(o.lifecycle_seq, o.tombstoned,
        (SELECT md5(string_agg(concat(a.id, ':', a.last_exposure_publication), E'\\n' ORDER BY a.id))
         FROM platform.endpoint_vulnerability_assessments a WHERE a.device_uid=o.uid),
        (SELECT md5(string_agg(concat_ws(':', w.package_identity_key, w.cve_id, w.payload), E'\\n'
           ORDER BY w.package_identity_key, w.cve_id))
         FROM platform.exposure_fact_watermarks w WHERE w.device_uid=o.uid),
        (SELECT md5(string_agg(concat(d.kind, ':', d.ordinal, ':', d.payload), E'\\n'
           ORDER BY d.kind, d.ordinal))
         FROM platform.exposure_dimension_state d
         WHERE (d.kind, d.ordinal) IN (
           SELECT k.kind, k.ordinal FROM (
             SELECT a.last_exposure_publication FROM platform.endpoint_vulnerability_assessments a
             WHERE a.device_uid=o.uid
             UNION ALL
             SELECT w.payload FROM platform.exposure_fact_watermarks w WHERE w.device_uid=o.uid
           ) p(body)
           CROSS JOIN LATERAL (VALUES ('cve', (body->>'cve_ord')::bigint),
             ('package', (body->>'pkgver_ord')::bigint)) k(kind, ordinal))))
       FROM platform.device_fleet_ordinals o WHERE o.ordinal=t.ord),
      jsonb_build_array(GREATEST(f.complete, s.complete), GREATEST(f.aborted, s.aborted),
        (SELECT jsonb_agg(r ORDER BY r) FROM unnest(f.repairing || COALESCE(s.repairing, '{}')) r)))
      AS version
    FROM unnest(#{ordinals}) t(ord)
    CROSS JOIN (#{@settlement} FROM platform.exposure_snapshot_generations g
      WHERE g.control->>'scope' IS NULL) f
    LEFT JOIN (#{@settlement}, (g.control->>'scope')::bigint AS scope
      FROM platform.exposure_snapshot_generations g
      WHERE (g.control->>'scope')::bigint = ANY(#{ordinals}) GROUP BY 4) s ON s.scope=t.ord
    """
  end

  def version(reader, ordinal) do
    [[_, token]] = Postgrex.query!(reader, versions("ARRAY[$1::bigint]"), [ordinal]).rows
    token
  end

  def park(ordinal, comparison, replacement?) do
    Repo.transaction(fn ->
      if replacement?, do: ExposureSnapshotScopes.request(ordinal)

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
  w.version = v.version
    AND c.status='matched' AND (c.control->>'started_at')::timestamp=w.comparison_started_at
    AND c.checked_at >= now()-interval '1 day'
    AND NOT EXISTS (SELECT FROM platform.exposure_reconciliation_checks f
      WHERE f.device_ord=0 AND (f.control->>'started_at')::timestamp > w.comparison_started_at)
  """

  def held?(ordinal) do
    Repo.query!(
      """
      WITH v AS (#{versions("ARRAY[$1::bigint]")})
      SELECT 1 FROM platform.exposure_snapshot_waits w
      JOIN platform.exposure_reconciliation_checks c USING (device_ord)
      JOIN v USING (device_ord)
      WHERE w.device_ord=$1 AND #{@unchanged}
      """,
      [ordinal]
    ).rows == [[1]]
  end

  defp sweep(direction) do
    # Rotate before enqueue. Conflicts and crashes leave the durable wait
    # eligible for a later pass. Check the whole page in one round trip and
    # summarize the fleet and scoped generations once for that page.
    rows =
      Repo.query!(
        """
        WITH page AS (
          SELECT device_ord FROM platform.exposure_snapshot_waits
          WHERE due_at<=now() OR $1 ORDER BY due_at,device_ord LIMIT 500 FOR UPDATE SKIP LOCKED
        ), rotated AS (
          UPDATE platform.exposure_snapshot_waits w SET due_at=now()+interval '2 minutes'
          FROM page WHERE page.device_ord=w.device_ord RETURNING w.*
        ), v AS (#{versions("(SELECT array_agg(device_ord) FROM rotated WHERE NOT $1)")})
        SELECT w.device_ord, CASE WHEN $1 THEN false ELSE (#{@unchanged}) END
        FROM rotated w JOIN platform.exposure_reconciliation_checks c USING (device_ord)
        LEFT JOIN v USING (device_ord)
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
