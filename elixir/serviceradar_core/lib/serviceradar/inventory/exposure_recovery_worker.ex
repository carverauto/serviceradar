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

  require Logger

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
    COALESCE(bool_or(g.status='aborted' AND jsonb_array_length(g.control->'repairs')>0), false)
      AS repairing
  """

  # Read the same token in the comparison snapshot and at wake time. The source
  # part digests every input the device comparison reads, one row hash each.
  # The settlement part changes only when a generation settles, not while a
  # publisher records and clears pages. Outstanding aborted repairs stay on the
  # verified recovery path, so a device never waits passively on them.
  @versions """
  SELECT t.ord AS device_ord, jsonb_build_array(
    (SELECT jsonb_build_array(o.lifecycle_seq, o.tombstoned,
      (SELECT md5(string_agg(md5(concat(a.id, ':', a.last_exposure_publication, ':',
         jsonb_build_array(a.last_transition_seq,
           platform.exposure_assessment_actionable(a.status, a.assessment, a.disposition),
           v.ordinal, a.source_scope, a.severity, a.cvss_score, a.kev, a.exploit_available,
           COALESCE(btrim(a.fixed_version), '') <> ''))), '' ORDER BY a.id))
       FROM platform.endpoint_vulnerability_assessments a
       LEFT JOIN platform.exposure_package_version_ordinals v
         ON v.package_identity_key = a.package_identity_key
         AND v.installed_version = COALESCE(a.installed_version, '')
       WHERE a.device_uid=o.uid),
      (SELECT md5(string_agg(md5(concat_ws(':', w.package_identity_key, w.cve_id, w.payload)), ''
         ORDER BY w.package_identity_key, w.cve_id))
       FROM platform.exposure_fact_watermarks w WHERE w.device_uid=o.uid),
      (SELECT md5(string_agg(md5(concat(d.kind, ':', d.ordinal, ':', d.payload)), ''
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
    jsonb_build_array(GREATEST(f.complete, s.complete), GREATEST(f.aborted, s.aborted)))
    AS version, f.repairing OR COALESCE(s.repairing, false) AS repairing
  FROM unnest($1::bigint[]) t(ord)
  CROSS JOIN (#{@settlement} FROM platform.exposure_snapshot_generations g
    WHERE (g.control->>'scope')::bigint IS NULL) f
  LEFT JOIN (#{@settlement}, (g.control->>'scope')::bigint AS scope
    FROM platform.exposure_snapshot_generations g
    WHERE (g.control->>'scope')::bigint = ANY($1::bigint[]) GROUP BY 4) s ON s.scope=t.ord
  """

  def version(reader, ordinal) do
    case Postgrex.query!(reader, @versions, [[ordinal]]).rows do
      [[_, token, false]] -> token
      [[_, _token, true]] -> nil
    end
  end

  def park(ordinal, comparison, replacement?) do
    Repo.transaction(fn ->
      if replacement?, do: ExposureSnapshotScopes.request!(ordinal)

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

  @held """
  SELECT w.device_ord, COALESCE(w.version = v.version AND NOT v.repairing
    AND c.status='matched' AND (c.control->>'started_at')::timestamp=w.comparison_started_at
    AND c.checked_at >= now()-interval '1 day'
    AND NOT EXISTS (SELECT FROM platform.exposure_reconciliation_checks f
      WHERE f.device_ord=0 AND (f.control->>'started_at')::timestamp > w.comparison_started_at),
    false)
  FROM platform.exposure_snapshot_waits w
  JOIN platform.exposure_reconciliation_checks c USING (device_ord)
  LEFT JOIN v USING (device_ord)
  WHERE w.device_ord = ANY($1::bigint[])
  """

  defp states(ordinals), do: Repo.query!("WITH v AS (#{@versions}) #{@held}", [ordinals]).rows

  def held?(ordinal), do: states([ordinal]) == [[ordinal, true]]

  defp sweep(direction) do
    # Commit the rotation first, so later waits stay reachable. Each group
    # summarizes the fleet and scoped generations once under a short timeout;
    # a group that cannot be read wakes its devices to recheck individually.
    ordinals =
      Enum.map(
        Repo.query!(
          """
          WITH page AS (
            SELECT device_ord FROM platform.exposure_snapshot_waits
            WHERE due_at<=now() OR $1 ORDER BY due_at,device_ord LIMIT 500 FOR UPDATE SKIP LOCKED
          )
          UPDATE platform.exposure_snapshot_waits w SET due_at=now()+interval '2 minutes'
          FROM page WHERE page.device_ord=w.device_ord RETURNING w.device_ord
          """,
          [direction == :reverse]
        ).rows,
        &hd/1
      )

    ordinals
    |> Enum.chunk_every(50)
    |> Enum.each(&wake_changed(direction, &1))

    length(ordinals)
  end

  defp wake_changed(:reverse, group), do: Enum.each(group, &wake(:reverse, &1))

  defp wake_changed(:forward, group) do
    Enum.each(changed(group), &wake(:forward, &1))
  end

  defp changed(group) do
    {:ok, ordinals} =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL statement_timeout = '10s'")
        for [ord, false] <- states(group), do: ord
      end)

    ordinals
  rescue
    error in [DBConnection.ConnectionError] ->
      inconclusive(group, error)

    error in [Postgrex.Error] ->
      if error.postgres[:code] == :query_canceled,
        do: inconclusive(group, error),
        else: reraise(error, __STACKTRACE__)
  end

  defp inconclusive(group, error) do
    Logger.warning(
      "Exposure wait version read deferred to #{length(group)} device rechecks: " <>
        Exception.message(error)
    )

    group
  end

  defp wake(direction, ord) do
    {:ok, _} =
      Repo.transaction(fn ->
        waiting =
          Repo.query!(
            "SELECT 1 FROM platform.exposure_snapshot_waits WHERE device_ord=$1 FOR UPDATE",
            [ord]
          ).rows

        if waiting != [] do
          job = Oban.insert!(ExposureReconciliationWorker.new(%{"device_ord" => ord}))
          if direction == :reverse and not job.conflict? and is_integer(job.id), do: clear(ord)
        end
      end)
  end
end
