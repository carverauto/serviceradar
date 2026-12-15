defmodule ServiceRadar.Repo.Migrations.SupersedeDuplicateEndpointInventoryScans do
  @moduledoc """
  A device has one current endpoint inventory per collector: the newest scan.
  Before this was enforced, an agent enrolled again under a new id left the scan
  of its old id current beside the new one, and the device was assessed for the
  packages of both. This stops the older scans from being current, and their
  packages with them. Nothing is deleted, so retention removes them later like
  any other earlier scan. Running it again changes nothing.

  The packages that stop being current queue their devices for a new assessment,
  which resolves the findings only the older scans named.

  serviceradar:allow-startup-maintenance: a one-off, idempotent repair bounded
  to devices with more than one current scan per collector. It only sets
  current to false on the older of those scans and on the packages that
  reference them, through the current-scan rows, and deletes nothing.
  """
  use Ecto.Migration

  def up do
    execute("""
    WITH superseded AS (
      UPDATE platform.endpoint_inventory_scans AS scan
      SET current = FALSE, updated_at = now() AT TIME ZONE 'utc'
      FROM (
        SELECT id, row_number() OVER (
                 PARTITION BY device_uid, collector_name
                 ORDER BY last_scan_at DESC NULLS LAST, inserted_at DESC, id DESC) AS rank
        FROM platform.endpoint_inventory_scans
        WHERE device_uid IS NOT NULL AND current
      ) AS ranked
      WHERE scan.id = ranked.id AND ranked.rank > 1
      RETURNING scan.id
    )
    UPDATE platform.endpoint_inventory_packages AS package
    SET current = FALSE, updated_at = now() AT TIME ZONE 'utc'
    FROM superseded
    WHERE package.scan_ref = superseded.id AND package.current
    """)
  end

  # The scans were superseded, not lost: which one was current is not recorded.
  def down, do: :ok
end
