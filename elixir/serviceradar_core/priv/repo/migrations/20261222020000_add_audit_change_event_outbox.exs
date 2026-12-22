defmodule ServiceRadar.Repo.Migrations.AddAuditChangeEventOutbox do
  @moduledoc """
  Adds the durable audit change event outbox, source registry, scope snapshot
  trigger, and base-table capture triggers for `AUDIT_CHANGE_EVENTS`.
  """

  use Ecto.Migration

  @sources [
    {"recording.holds", "camera_recording_holds", "recording", "recording_hold",
     "capture_audit_recording_holds"},
    {"recording.policies", "camera_recording_policies", "recording", "recording_policy",
     "capture_audit_recording_policies"},
    {"recording.archive_settings", "camera_recording_archive_settings", "recording",
     "recording_archive_settings", "capture_audit_recording_archive_settings"},
    {"recording.storage_settings", "camera_nvr_storage_settings", "recording",
     "recording_storage_settings", "capture_audit_recording_storage_settings"},
    {"recording.dispositions", "camera_recording_dispositions", "recording",
     "recording_disposition", "capture_audit_recording_dispositions"},
    {"recording.camera_availability", "camera_sources", "recording", "camera_source",
     "capture_audit_recording_camera_availability"},
    {"recording.access", "camera_recording_access_audits", "recording", "recording_access_audit",
     "capture_audit_recording_access"},
    {"ash_events:api_events", "api_events", "ash_events", "api_event",
     "capture_audit_ash_events_api_events"}
  ]

  def up do
    create table(:audit_event_settings, prefix: "platform", primary_key: false) do
      add :id, :boolean, primary_key: true, default: true
      add :enabled, :boolean, null: false, default: false
    end

    execute("ALTER TABLE platform.audit_event_settings ADD CHECK (id)")
    execute("INSERT INTO platform.audit_event_settings DEFAULT VALUES")

    create table(:audit_event_sources, prefix: "platform", primary_key: false) do
      add :source_id, :text, primary_key: true
      add :source_table, :text, null: false
      add :trigger_name, :text, null: false
      add :enabled, :boolean, null: false, default: false

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('UTC', now())")
    end

    create table(:audit_event_outbox, prefix: "platform", primary_key: false) do
      add :id, :bigserial, primary_key: true
      add :subject, :text, null: false
      add :payload, :map, null: false

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('UTC', now())")
    end

    execute("""
    ALTER TABLE platform.audit_event_outbox
      ADD CONSTRAINT audit_event_subject_prefix CHECK (subject LIKE 'audit.%'),
      ADD CONSTRAINT audit_event_wire_limit CHECK (octet_length(payload::text) <= 32768)
    """)

    for {source_id, table_name, _sys, _res_type, trigger_name} <- @sources do
      execute("""
      INSERT INTO platform.audit_event_sources(source_id, source_table, trigger_name, enabled)
      VALUES ('#{source_id}', '#{table_name}', '#{trigger_name}', false)
      ON CONFLICT (source_id) DO NOTHING
      """)
    end

    execute("""
    CREATE FUNCTION platform.redact_audit_jsonb(input jsonb) RETURNS jsonb
    LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog AS $$
    DECLARE
      k text;
      v jsonb;
      out jsonb := '{}'::jsonb;
    BEGIN
      IF input IS NULL OR jsonb_typeof(input) <> 'object' THEN
        RETURN input;
      END IF;
      FOR k, v IN SELECT * FROM jsonb_each(input) LOOP
        IF lower(k) ~ '(password|secret|token|credential|private_key|access_key|api_key|authorization|headers)' THEN
          out := out || jsonb_build_object(k, to_jsonb('[redacted]'::text));
        ELSIF jsonb_typeof(v) = 'object' THEN
          out := out || jsonb_build_object(k, platform.redact_audit_jsonb(v));
        ELSE
          out := out || jsonb_build_object(k, v);
        END IF;
      END LOOP;
      RETURN out;
    END;
    $$
    """)

    execute("""
    CREATE FUNCTION platform.capture_audit_scope_snapshot() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog AS $$
    DECLARE
      enabled_sources jsonb;
      rec_enabled boolean := false;
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM platform.audit_event_settings WHERE enabled) THEN
        RETURN NULL;
      END IF;

      SELECT coalesce(jsonb_agg(source_id ORDER BY source_id), '[]'::jsonb)
      INTO enabled_sources
      FROM platform.audit_event_sources
      WHERE enabled;

      SELECT coalesce((SELECT enabled FROM platform.camera_recording_event_settings WHERE id), false)
      INTO rec_enabled;

      IF rec_enabled THEN
        enabled_sources := jsonb_build_array('camera.recording.blocks.v1') || enabled_sources;
      END IF;

      INSERT INTO platform.audit_event_outbox(subject, payload)
      VALUES (
        'audit.scope.v1',
        jsonb_build_object(
          'schema_version', 1,
          'sources', enabled_sources,
          'generated_at', to_char(timezone('UTC', now()), 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        )
      );
      RETURN NULL;
    END;
    $$
    """)

    execute("""
    CREATE TRIGGER capture_audit_scope_snapshot
    AFTER INSERT OR UPDATE OR DELETE ON platform.audit_event_sources
    FOR EACH STATEMENT EXECUTE FUNCTION platform.capture_audit_scope_snapshot()
    """)

    execute("""
    CREATE FUNCTION platform.capture_audit_change_event() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog AS $$
    DECLARE
      src_id text := TG_ARGV[0];
      src_sys text := TG_ARGV[1];
      res_type text := TG_ARGV[2];
      subject_suffix text;
      actor text;
      chg_src text;
      before_doc jsonb;
      after_doc jsonb;
      rec_id text;
      event jsonb;
      raw_text text;
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM platform.audit_event_settings WHERE enabled) THEN
        RETURN coalesce(NEW, OLD);
      END IF;

      IF NOT EXISTS (
        SELECT 1 FROM platform.audit_event_sources WHERE source_id = src_id AND enabled
      ) THEN
        RETURN coalesce(NEW, OLD);
      END IF;

      actor := nullif(btrim(coalesce(current_setting('serviceradar.actor_id', true), '')), '');
      chg_src := coalesce(
        nullif(btrim(coalesce(current_setting('serviceradar.change_source', true), '')), ''),
        'unknown'
      );

      IF TG_OP = 'INSERT' THEN
        before_doc := NULL;
        after_doc := platform.redact_audit_jsonb(to_jsonb(NEW));
        rec_id := coalesce(after_doc ->> 'id', '');
      ELSIF TG_OP = 'UPDATE' THEN
        before_doc := platform.redact_audit_jsonb(to_jsonb(OLD));
        after_doc := platform.redact_audit_jsonb(to_jsonb(NEW));
        rec_id := coalesce(after_doc ->> 'id', before_doc ->> 'id', '');
      ELSE
        before_doc := platform.redact_audit_jsonb(to_jsonb(OLD));
        after_doc := NULL;
        rec_id := coalesce(before_doc ->> 'id', '');
      END IF;

      subject_suffix := src_id;
      event := jsonb_build_object(
        'schema_version', 1,
        'source_id', src_id,
        'source_system', src_sys,
        'source_table', TG_TABLE_NAME,
        'resource', src_id,
        'resource_type', res_type,
        'action', lower(TG_OP),
        'record_id', rec_id,
        'actor_id', actor,
        'change_source', chg_src,
        'before', before_doc,
        'after', after_doc,
        'occurred_at', to_char(timezone('UTC', now()), 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      );

      raw_text := event::text;
      IF octet_length(raw_text) > 30000 THEN
        event := jsonb_build_object(
          'schema_version', 1,
          'source_id', src_id,
          'source_system', src_sys,
          'source_table', TG_TABLE_NAME,
          'resource', src_id,
          'resource_type', res_type,
          'action', lower(TG_OP),
          'record_id', rec_id,
          'actor_id', actor,
          'change_source', chg_src,
          'before', NULL,
          'after', NULL,
          'truncated', true,
          'changes_sha256', encode(sha256(convert_to(raw_text, 'UTF8')), 'hex'),
          'occurred_at', to_char(timezone('UTC', now()), 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        );
      END IF;

      INSERT INTO platform.audit_event_outbox(subject, payload)
      VALUES ('audit.changes.v1.' || subject_suffix, event);

      RETURN coalesce(NEW, OLD);
    END;
    $$
    """)

    for {source_id, table_name, src_sys, res_type, trigger_name} <- @sources do
      execute("""
      CREATE TRIGGER #{trigger_name}
      AFTER INSERT OR UPDATE OR DELETE ON platform.#{table_name}
      FOR EACH ROW EXECUTE FUNCTION platform.capture_audit_change_event('#{source_id}', '#{src_sys}', '#{res_type}')
      """)
    end
  end

  def down do
    for {_source_id, table_name, _sys, _res_type, trigger_name} <- @sources do
      execute("DROP TRIGGER IF EXISTS #{trigger_name} ON platform.#{table_name}")
    end

    execute("DROP TRIGGER IF EXISTS capture_audit_scope_snapshot ON platform.audit_event_sources")
    execute("DROP FUNCTION IF EXISTS platform.capture_audit_change_event()")
    execute("DROP FUNCTION IF EXISTS platform.capture_audit_scope_snapshot()")
    execute("DROP FUNCTION IF EXISTS platform.redact_audit_jsonb(jsonb)")
    drop table(:audit_event_outbox, prefix: "platform")
    drop table(:audit_event_sources, prefix: "platform")
    drop table(:audit_event_settings, prefix: "platform")
  end
end
