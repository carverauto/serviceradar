defmodule ServiceRadar.Repo.Migrations.AddRunningKernelToEndpointInventoryScans do
  @moduledoc """
  Adds the release of the running kernel to the scans.

  It is a column of the scan and not a package, because a restart changes it
  while the installed packages stay the same. Null means that the agent does not
  report it, and an empty text that the host has no kernel of its own.
  """

  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    execute("""
    ALTER TABLE platform.endpoint_inventory_scans
      ADD COLUMN IF NOT EXISTS running_kernel text
    """)
  end

  def down do
    execute("ALTER TABLE platform.endpoint_inventory_scans DROP COLUMN IF EXISTS running_kernel")
  end
end
