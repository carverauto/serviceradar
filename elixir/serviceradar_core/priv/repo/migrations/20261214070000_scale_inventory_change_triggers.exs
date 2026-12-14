defmodule ServiceRadar.Repo.Migrations.ScaleInventoryChangeTriggers do
  @moduledoc """
  Keeps the time of the change triggers of the vulnerability matcher in
  proportion to the rows of the statement.

  The triggers joined the old and the new rows of a statement. PostgreSQL has no
  statistics for transition tables and joined them row by row: promoting a scan
  of 5,000 packages took longer than the ingest may take, so the scan was lost.
  Set operations are sorted or hashed, whatever the planner assumes.

  serviceradar:allow-startup-maintenance - DML appears only inside trigger
  functions that run with later inventory and advisory writes.
  """

  use Ecto.Migration

  def up do
    execute("""
    CREATE OR REPLACE FUNCTION platform.endpoint_vulnerability_inventory_changed() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN
        PERFORM platform.endpoint_vulnerability_enqueue_devices(
          ARRAY(SELECT DISTINCT device_uid FROM new_rows WHERE current),
          'inventory_changed');
      ELSIF TG_OP = 'DELETE' THEN
        PERFORM platform.endpoint_vulnerability_enqueue_devices(
          ARRAY(SELECT DISTINCT device_uid FROM old_rows WHERE current),
          'inventory_changed');
      ELSE
        PERFORM platform.endpoint_vulnerability_enqueue_devices(
          ARRAY(
            WITH before AS (
              SELECT o.device_uid, to_jsonb(o) - 'updated_at' AS content
              FROM old_rows o WHERE o.current
            ), after AS (
              SELECT n.device_uid, to_jsonb(n) - 'updated_at' AS content
              FROM new_rows n WHERE n.current
            )
            SELECT DISTINCT changed.device_uid
            FROM (
              (TABLE before EXCEPT TABLE after) UNION ALL (TABLE after EXCEPT TABLE before)
            ) AS changed
          ),
          'inventory_changed');
      END IF;
      RETURN NULL;
    END;
    $$
    """)

    execute("""
    CREATE OR REPLACE FUNCTION platform.endpoint_vulnerability_advisory_changed() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      ignored text[] := ARRAY['inserted_at', 'updated_at', 'generation', 'ordinal', 'snapshot_ref'];
      changed_ids uuid[];
      changed_cve_ids text[];
    BEGIN
      IF TG_TABLE_NAME = 'vulnerability_advisories' THEN
        IF TG_OP = 'INSERT' THEN
          PERFORM platform.endpoint_vulnerability_record_advisory_changes(
            ARRAY(SELECT id FROM new_rows), ARRAY(SELECT cve_id FROM new_rows));
        ELSIF TG_OP = 'DELETE' THEN
          PERFORM platform.endpoint_vulnerability_record_advisory_changes(
            ARRAY(SELECT id FROM old_rows), ARRAY(SELECT cve_id FROM old_rows));
        ELSE
          SELECT array_agg(changed.id ORDER BY changed.id),
                 array_agg(changed.cve_id ORDER BY changed.id)
          INTO changed_ids, changed_cve_ids
          FROM (
            SELECT n.id, n.cve_id, to_jsonb(n) - ignored FROM new_rows n
            EXCEPT
            SELECT o.id, o.cve_id, to_jsonb(o) - ignored FROM old_rows o
          ) AS changed;

          PERFORM platform.endpoint_vulnerability_record_advisory_changes(
            changed_ids, changed_cve_ids);
        END IF;
      ELSE
        -- advisory_coordinates and advisory_package_assertions: the parent
        -- advisory's CVE is resolved when the change is processed.
        IF TG_OP = 'INSERT' THEN
          PERFORM platform.endpoint_vulnerability_record_advisory_changes(
            ARRAY(SELECT DISTINCT advisory_ref FROM new_rows), NULL::text[]);
        ELSIF TG_OP = 'DELETE' THEN
          PERFORM platform.endpoint_vulnerability_record_advisory_changes(
            ARRAY(SELECT DISTINCT advisory_ref FROM old_rows), NULL::text[]);
        ELSE
          PERFORM platform.endpoint_vulnerability_record_advisory_changes(
            ARRAY(
              WITH before AS (
                SELECT o.advisory_ref, to_jsonb(o) - ignored AS content FROM old_rows o
              ), after AS (
                SELECT n.advisory_ref, to_jsonb(n) - ignored AS content FROM new_rows n
              )
              SELECT DISTINCT changed.advisory_ref
              FROM (
                (TABLE before EXCEPT TABLE after) UNION ALL (TABLE after EXCEPT TABLE before)
              ) AS changed
            ),
            NULL::text[]);
        END IF;
      END IF;
      RETURN NULL;
    END;
    $$
    """)
  end

  # The functions record the same changes as before, only faster.
  def down, do: :ok
end
