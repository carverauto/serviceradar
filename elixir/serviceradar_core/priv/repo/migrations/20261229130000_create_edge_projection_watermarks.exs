defmodule ServiceRadar.Repo.Migrations.CreateEdgeProjectionWatermarks do
  @moduledoc """
  Per-producer current-state watermarks for late edge-record admission
  (openspec add-edge-production-time-admission, Decision 7, owner decisions 2026-11-17).

  Keyed by `(contract_id, contract_version, network_scope_id, producer_assignment_id)`
  without a foreign key, so late records of a deleted assignment still compare against
  the newest `produced_at` applied to current state.
  """

  use Ecto.Migration

  @prefix "platform"
  @table :edge_projection_watermarks

  def change do
    create table(@table, primary_key: false, prefix: @prefix) do
      add(:contract_id, :text, null: false, primary_key: true)
      add(:contract_version, :integer, null: false, primary_key: true)
      add(:network_scope_id, :uuid, null: false, primary_key: true)
      add(:producer_assignment_id, :uuid, null: false, primary_key: true)
      add(:newest_produced_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create(index(@table, [:newest_produced_at], prefix: @prefix))
  end
end
