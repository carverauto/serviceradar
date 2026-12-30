defmodule ServiceRadar.Edge.ProjectionWatermark do
  @moduledoc """
  Tracks the newest `produced_at` applied to current state per producer
  (`platform.edge_projection_watermarks`, keyed by contract id, contract version,
  network scope, and producer assignment).

  A late PRIMARY record older than its producer's watermark must not regress current
  state (openspec add-edge-production-time-admission, Decision 7):

    * `superseded?/3` checks the watermark before `publish/3` so a superseded
      `:current_state_only` late record avoids external side effects.
    * `upsert_and_check!/3` atomically advances the watermark inside the ledger
      transaction keeping `GREATEST(existing, produced_at)` and returns whether
      `produced_at` is strictly older than the resulting watermark (which is
      equivalent to being strictly older than the prior watermark, with no race
      on concurrent first inserts).
  """

  alias Serviceradar.Edge.V1.EdgeRecordV1

  @doc "Whether `produced_at` is strictly older than the producer's stored watermark."
  @spec superseded?(module(), EdgeRecordV1.t(), DateTime.t()) :: boolean()
  def superseded?(repo, %EdgeRecordV1{} = record, %DateTime{} = produced_at) do
    sql = """
    SELECT newest_produced_at
      FROM platform.edge_projection_watermarks
     WHERE contract_id = $1::text
       AND contract_version = $2::integer
       AND network_scope_id = $3::uuid
       AND producer_assignment_id = $4::uuid
    """

    case repo.query!(sql, key(record)) do
      %{rows: []} -> false
      %{rows: [[prior]]} -> DateTime.before?(produced_at, to_utc_datetime(prior))
    end
  end

  @doc """
  Atomically advances the producer's watermark to `GREATEST(existing, produced_at)`
  and returns `true` when `produced_at` is strictly older than the prior watermark.
  """
  @spec upsert_and_check!(module(), EdgeRecordV1.t(), DateTime.t()) :: boolean()
  def upsert_and_check!(repo, %EdgeRecordV1{} = record, %DateTime{} = produced_at) do
    sql = """
    INSERT INTO platform.edge_projection_watermarks
      (contract_id, contract_version, network_scope_id, producer_assignment_id, newest_produced_at, updated_at)
    VALUES ($1::text, $2::integer, $3::uuid, $4::uuid, $5, now())
    ON CONFLICT (contract_id, contract_version, network_scope_id, producer_assignment_id) DO UPDATE
      SET newest_produced_at =
            GREATEST(platform.edge_projection_watermarks.newest_produced_at, EXCLUDED.newest_produced_at),
          updated_at = CASE
            WHEN EXCLUDED.newest_produced_at > platform.edge_projection_watermarks.newest_produced_at
            THEN now()
            ELSE platform.edge_projection_watermarks.updated_at
          END
    RETURNING newest_produced_at
    """

    %{rows: [[newest]]} = repo.query!(sql, key(record) ++ [produced_at])
    DateTime.before?(produced_at, to_utc_datetime(newest))
  end

  defp to_utc_datetime(%DateTime{} = dt), do: dt
  defp to_utc_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp key(%EdgeRecordV1{
         output_contract: %{contract_id: contract_id, contract_version: contract_version},
         network_scope_id: network_scope_id,
         producer_context: %{producer_assignment_id: producer_assignment_id}
       }) do
    [contract_id, contract_version, network_scope_id, producer_assignment_id]
  end
end
