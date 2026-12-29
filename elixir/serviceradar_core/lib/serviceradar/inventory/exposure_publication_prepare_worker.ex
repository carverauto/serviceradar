defmodule ServiceRadar.Inventory.ExposurePublicationPrepareWorker do
  @moduledoc """
  Prepares missing source publications in bounded, restartable pages.

  Each page and its Oban cursor commit together. A completed pass is preparation
  evidence, not snapshot readiness: rows created behind the cursor, pending
  restores, delivery journals and warehouse reconciliation still need checking
  by the snapshot coordinator. Retired assessments wait for authorized restore.
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 10,
    unique: [period: :infinity, fields: [:worker], states: :incomplete]

  import Ecto.Query

  alias ServiceRadar.Inventory.ExposureSnapshotScopes
  alias ServiceRadar.Repo

  @page_size 500
  @outbox_limit 10_000

  @impl Oban.Worker
  def new(args, opts) do
    queue = ServiceRadar.Inventory.ExposureRecoveryWorker.queue(:exposure_preparation)
    super(args, Keyword.put(opts, :queue, queue))
  end

  @impl Oban.Worker
  def perform(%Oban.Job{id: id}) when is_integer(id) do
    case Repo.transaction(fn -> prepare_page(id) end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_page(id) do
    Repo.query!("SET LOCAL statement_timeout = '30s'")
    Repo.query!("SET LOCAL lock_timeout = '2s'")
    job = Repo.one!(from(j in Oban.Job, where: j.id == ^id, lock: "FOR UPDATE"))

    if outbox_full?() do
      {:snooze, 30}
    else
      stage = Map.get(job.args, "stage", "lifecycle")
      {rows, next_stage} = page(stage, job.args)
      results = prepare(stage, rows)
      prepared = Map.get(results, :prepared, 0)
      deferred = Map.get(results, :deferred, 0)

      args =
        job.args
        |> Map.put("stage", if(rows == [], do: next_stage, else: stage))
        |> Map.put("cursor", if(rows == [], do: nil, else: cursor(stage, List.last(rows))))
        |> Map.update("prepared", prepared, &(&1 + prepared))
        |> Map.update("deferred", deferred, &(&1 + deferred))

      Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [args: args])

      :telemetry.execute(
        [:serviceradar, :exposure, :publication, :preparation],
        %{scanned: length(rows), prepared: prepared, deferred: deferred},
        %{stage: stage}
      )

      if args["stage"] == "done" do
        # Preparing scopes parked with backoff may now be due.
        ExposureSnapshotScopes.ensure_publisher()
      else
        {:snooze, 1}
      end
    end
  end

  defp outbox_full? do
    [[count]] =
      Repo.query!("""
      SELECT count(*) FROM (
        (SELECT 1 FROM platform.exposure_transition_outbox LIMIT #{@outbox_limit})
        UNION ALL
        (SELECT 1 FROM platform.exposure_dimension_outbox LIMIT #{@outbox_limit})
      ) pending
      """).rows

    count >= @outbox_limit
  end

  defp page("lifecycle", args) do
    rows =
      Repo.query!(
        """
        SELECT ordinal, uid, tombstoned AND lifecycle_seq = 0
        FROM platform.device_fleet_ordinals
        WHERE ordinal > $1 AND ($2::text IS NULL OR uid = $2)
        ORDER BY ordinal LIMIT #{@page_size}
        """,
        [args["cursor"] || 0, args["device_uid"]]
      ).rows

    {rows, "assessments"}
  end

  defp page("assessments", args) do
    after_id = Ecto.UUID.dump!(args["cursor"] || "00000000-0000-0000-0000-000000000000")
    device_uid = args["device_uid"]

    {filter_sql, params} =
      if is_nil(device_uid) do
        {"WHERE id > $1", [after_id]}
      else
        {"WHERE id > $1 AND device_uid = $2", [after_id, device_uid]}
      end

    rows =
      Repo.query!(
        """
        WITH page AS MATERIALIZED (
          SELECT id, device_uid, package_identity_key, cve_id, last_exposure_publication
          FROM platform.endpoint_vulnerability_assessments
          #{filter_sql}
          ORDER BY id
          LIMIT #{@page_size}
        )
        SELECT a.id::text, a.device_uid, a.package_identity_key, a.cve_id,
          a.last_exposure_publication IS NULL OR
          o.uid IS NULL OR
          cve.ordinal IS NULL OR
          pkg.ordinal IS NULL
        FROM page a
        LEFT JOIN platform.device_fleet_ordinals o
          ON o.uid = a.device_uid
          AND o.ordinal = (a.last_exposure_publication->>'device_ord')::bigint
        LEFT JOIN platform.exposure_dimension_state cve
          ON cve.kind = 'cve'
          AND cve.ordinal = (a.last_exposure_publication->>'cve_ord')::bigint
        LEFT JOIN platform.exposure_dimension_state pkg
          ON pkg.kind = 'package'
          AND pkg.ordinal = (a.last_exposure_publication->>'pkgver_ord')::bigint
        ORDER BY a.id
        """,
        params
      ).rows

    {rows, "watermarks"}
  end

  defp page("watermarks", args) do
    [uid, package, cve] = args["cursor"] || ["", "", ""]
    device_uid = args["device_uid"]

    {filter_sql, params} =
      if is_nil(device_uid) do
        {"WHERE (device_uid, package_identity_key, cve_id) > ($1, $2, $3)", [uid, package, cve]}
      else
        {"WHERE (device_uid, package_identity_key, cve_id) > ($1, $2, $3) AND device_uid = $4",
         [uid, package, cve, device_uid]}
      end

    rows =
      Repo.query!(
        """
        WITH page AS MATERIALIZED (
          SELECT device_uid, package_identity_key, cve_id, payload
          FROM platform.exposure_fact_watermarks
          #{filter_sql}
          ORDER BY device_uid, package_identity_key, cve_id
          LIMIT #{@page_size}
        )
        SELECT w.device_uid, w.package_identity_key, w.cve_id,
          w.payload IS NULL OR
          o.uid IS NULL OR
          cve.ordinal IS NULL OR
          pkg.ordinal IS NULL
        FROM page w
        LEFT JOIN platform.device_fleet_ordinals o
          ON o.uid = w.device_uid
          AND o.ordinal = (w.payload->>'device_ord')::bigint
        LEFT JOIN platform.exposure_dimension_state cve
          ON cve.kind = 'cve'
          AND cve.ordinal = (w.payload->>'cve_ord')::bigint
        LEFT JOIN platform.exposure_dimension_state pkg
          ON pkg.kind = 'package'
          AND pkg.ordinal = (w.payload->>'pkgver_ord')::bigint
        ORDER BY w.device_uid, w.package_identity_key, w.cve_id
        """,
        params
      ).rows

    {rows, "done"}
  end

  defp page("done", _args), do: {[], "done"}

  defp prepare(_stage, []), do: %{}

  defp prepare("lifecycle", rows), do: Enum.frequencies_by(rows, &prepare_lifecycle/1)

  defp prepare("assessments", rows) do
    repair(for [_id, uid, package, cve, true] <- rows, do: {uid, package, cve})
  end

  defp prepare("watermarks", rows) do
    repair(for [uid, package, cve, true] <- rows, do: {uid, package, cve})
  end

  defp prepare_lifecycle([_ordinal, uid, true]) do
    result =
      Repo.query!(
        "UPDATE platform.device_fleet_ordinals SET tombstoned = tombstoned WHERE uid = $1 AND tombstoned AND lifecycle_seq = 0",
        [uid]
      )

    if result.num_rows > 0, do: :prepared, else: :unchanged
  end

  defp prepare_lifecycle(_row), do: :unchanged

  defp repair([]), do: %{}

  defp repair(keys) do
    # Keep the page order and the per-key repair function, but make one
    # round trip inside the cursor transaction and leave the JSONB in Postgres.
    {uids, packages, cves} = :lists.unzip3(keys)

    result =
      Repo.query!(
        """
        SELECT platform.exposure_prepare_snapshot_publication(uid, package_key, cve) IS NOT NULL
        FROM unnest($1::text[], $2::text[], $3::text[]) WITH ORDINALITY AS k(uid, package_key, cve, ord)
        ORDER BY ord
        """,
        [uids, packages, cves]
      )

    Enum.frequencies_by(result.rows, fn
      [true] -> :prepared
      [false] -> :deferred
    end)
  end

  defp cursor("watermarks", [uid, package, cve, _missing]), do: [uid, package, cve]
  defp cursor(_stage, [key | _]), do: key
end
