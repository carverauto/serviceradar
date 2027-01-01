defmodule ServiceRadar.Repo.Migrations.CreateTopologyReplaySnapshots do
  @moduledoc """
  Creates `platform.topology_replay_snapshots` for bounded historical topology
  and directional link utilization replay.
  """
  use Ecto.Migration

  @prefix "platform"

  def up do
    create_if_not_exists table(:topology_replay_snapshots, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:captured_at, :utc_datetime_usec, null: false)
      add(:snapshot_version, :integer, null: false, default: 1)
      add(:node_count, :integer, null: false, default: 0)
      add(:edge_count, :integer, null: false, default: 0)
      add(:nodes, {:array, :map}, null: false, default: [])
      add(:edges, {:array, :map}, null: false, default: [])
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    execute("""
    CREATE INDEX IF NOT EXISTS topology_replay_snapshots_captured_at_desc_idx
      ON #{@prefix}.topology_replay_snapshots (captured_at DESC)
    """)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}'
          AND t.relname = 'topology_replay_snapshots'
          AND c.conname = 'topology_replay_snapshots_bounds_check'
      ) THEN
        ALTER TABLE #{@prefix}.topology_replay_snapshots
          ADD CONSTRAINT topology_replay_snapshots_bounds_check
          CHECK (snapshot_version >= 1 AND node_count >= 0 AND edge_count >= 0);
      END IF;
    END $$;
    """)
  end

  def down do
    drop_if_exists(table(:topology_replay_snapshots, prefix: @prefix))
  end
end
