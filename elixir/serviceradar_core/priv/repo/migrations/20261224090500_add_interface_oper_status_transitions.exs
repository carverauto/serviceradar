defmodule ServiceRadar.Repo.Migrations.AddInterfaceOperStatusTransitions do
  @moduledoc """
  Tracks operational status transitions on `platform.discovered_interfaces`
  without requiring time-series scans of historical observations.

    * `oper_status_changed_at` – timestamp when `if_oper_status` last changed
    * `prev_if_oper_status`    – prior `if_oper_status` before the last change
    * `last_up_at`             – timestamp when `if_oper_status` was last up (`1`)

  `platform.discovered_interfaces` is a regular current-state table keyed by
  `(device_id, interface_uid)`, so the transition index is built `CONCURRENTLY`.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @prefix "platform"
  @index "discovered_interfaces_oper_status_changed_at_idx"

  def up do
    alter table(:discovered_interfaces, prefix: @prefix) do
      add_if_not_exists :oper_status_changed_at, :utc_datetime_usec
      add_if_not_exists :prev_if_oper_status, :integer
      add_if_not_exists :last_up_at, :utc_datetime_usec
    end

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
    ON #{@prefix}.discovered_interfaces (if_oper_status, oper_status_changed_at)
    """)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@prefix}.#{@index}")

    alter table(:discovered_interfaces, prefix: @prefix) do
      remove_if_exists :last_up_at, :utc_datetime_usec
      remove_if_exists :prev_if_oper_status, :integer
      remove_if_exists :oper_status_changed_at, :utc_datetime_usec
    end
  end
end
