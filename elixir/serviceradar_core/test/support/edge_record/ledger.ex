defmodule ServiceRadar.TestSupport.EdgeRecord.Ledger do
  @moduledoc false

  alias ServiceRadar.Edge.PipelineStats
  alias ServiceRadar.Repo

  def set_slot_state!(execution_id, state) do
    %{num_rows: 1} =
      Repo.query!(
        """
        UPDATE platform.sweep_execution_slots
        SET state = $2
        WHERE id = $1::uuid
        """,
        [Ecto.UUID.dump!(execution_id), state]
      )
  end

  def ledger_row(record) do
    %{rows: [[semantic_envelope_sha256, record_sha256]]} =
      Repo.query!(
        "SELECT semantic_envelope_sha256, record_sha256 FROM platform.event_ledger WHERE network_scope_id = $1::uuid AND event_id = $2::uuid",
        [record.network_scope_id, record.event_id]
      )

    %{semantic_envelope_sha256: semantic_envelope_sha256, record_sha256: record_sha256}
  end

  def ledger_admission(record) do
    %{rows: [row]} =
      Repo.query!(
        """
        SELECT admission, late_produced_at, late_publication, late_reason,
               late_grant_issuer_key_id, late_gateway_id
          FROM platform.event_ledger
         WHERE network_scope_id = $1::uuid AND event_id = $2::uuid
        """,
        [record.network_scope_id, record.event_id]
      )

    row
  end

  # The UUIDv7 time of the record's event id, as the ledger stores `late_produced_at`.
  def produced_at(%{event_id: <<millis::48, _::80>>}),
    do: DateTime.from_unix!(millis * 1_000, :microsecond)

  # The record's contract row of this node's `PipelineStats`.
  def contract_counts(record) do
    label = record |> PipelineStats.contract_ref() |> PipelineStats.contract_label()
    {:ok, %{contracts: contracts}} = PipelineStats.snapshot()
    Enum.find(contracts, &(&1.contract == label))
  end

  def ledger_count(record) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM platform.event_ledger WHERE network_scope_id = $1::uuid AND event_id = $2::uuid",
        [record.network_scope_id, record.event_id]
      )

    count
  end

  def delivery_slot_row(record) do
    %{rows: [[record_sha256]]} =
      Repo.query!(
        "SELECT record_sha256 FROM platform.edge_delivery_slots WHERE network_scope_id = $1::uuid AND event_id = $2::uuid",
        [record.network_scope_id, record.event_id]
      )

    record_sha256
  end

  def delivery_slot_count(record) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM platform.edge_delivery_slots WHERE network_scope_id = $1::uuid",
        [record.network_scope_id]
      )

    count
  end

  def gauge_marker?(record) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM platform.sweep_host_gauge_pending WHERE event_id = $1::uuid",
        [record.event_id]
      )

    count == 1
  end

  def host_gauge_rows(agent_id, target) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT metric_name, value FROM platform.timeseries_metrics
        WHERE agent_id = $1 AND target_device_ip = $2 AND metric_name LIKE 'sweep.host.%'
        ORDER BY metric_name, timestamp
        """,
        [agent_id, target]
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  def sweep_batch_slot_count(record, batch) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*) FROM platform.edge_sweep_batch_slots
        WHERE network_scope_id = $1::uuid AND execution_id = $2::uuid
          AND execution_shard = $3::bigint AND assignment_epoch = $4::bigint
          AND batch_sequence = $5::bigint
        """,
        [
          record.network_scope_id,
          batch.execution_id,
          batch.execution_shard,
          batch.assignment_epoch,
          batch.batch_sequence
        ]
      )

    count
  end

  # The tuple version of each of the batch execution's host rows. The domain writes upsert, so
  # a re-applied projection keeps the row count; it cannot keep the tuple versions.
  def host_result_versions(batch) do
    %{rows: rows} =
      Repo.query!(
        "SELECT ctid::text, xmin::text FROM platform.sweep_host_results WHERE execution_id = $1::uuid ORDER BY ip",
        [batch.execution_id]
      )

    rows
  end
end
