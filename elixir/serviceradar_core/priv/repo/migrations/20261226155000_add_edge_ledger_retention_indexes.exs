defmodule ServiceRadar.Repo.Migrations.AddEdgeLedgerRetentionIndexes do
  @moduledoc """
  Adds `inserted_at` indexes on the edge-record ledger and delivery-slot tables
  so `ServiceRadar.Edge.EdgeLedgerRetentionWorker` prunes expired rows via index
  scans instead of full sequential scans across multi-million-row tables.

  All indexes are built `CONCURRENTLY` to avoid blocking edge ingest writes;
  DDL transactions and migration locks are disabled accordingly.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @delivery_slots_index "edge_delivery_slots_inserted_at_idx"
  @event_ledger_index "event_ledger_inserted_at_idx"
  @sweep_batch_slots_index "edge_sweep_batch_slots_inserted_at_idx"

  def up do
    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@delivery_slots_index}
    ON platform.edge_delivery_slots (inserted_at)
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@event_ledger_index}
    ON platform.event_ledger (inserted_at)
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@sweep_batch_slots_index}
    ON platform.edge_sweep_batch_slots (inserted_at)
    """)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@sweep_batch_slots_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@event_ledger_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@delivery_slots_index}")
  end
end
