defmodule ServiceRadarWebNGWeb.Api.NcmController.Presenters do
  @moduledoc """
  JSON serialization helpers for `ServiceRadarWebNGWeb.Api.NcmController`.
  """

  def profile_json(p) do
    %{
      "id" => p.id,
      "name" => p.name,
      "description" => p.description,
      "enabled" => p.enabled,
      "target_query" => p.target_query,
      "vendor_syntax" => p.vendor_syntax,
      "config_kinds" => p.config_kinds,
      "schedule_cron" => p.schedule_cron,
      "transport" => p.transport,
      "port" => p.port,
      "gnmi_encoding" => p.gnmi_encoding,
      "gnmi_origin" => p.gnmi_origin,
      "gnmi_paths" => p.gnmi_paths,
      "gnmi_tls_mode" => p.gnmi_tls_mode,
      "gnmi_port" => p.gnmi_port,
      "gnmi_server_name" => p.gnmi_server_name,
      "gnmi_write_enabled" => p.gnmi_write_enabled,
      "supersede_external_ncm" => p.supersede_external_ncm,
      "timeout_seconds" => p.timeout_seconds,
      "last_run_at" => p.last_run_at
    }
  end

  def revision_json(r, include_body?) do
    base = %{
      "id" => r.id,
      "device_uid" => r.device_uid,
      "source" => r.source,
      "config_kind" => r.config_kind,
      "vendor_syntax" => r.vendor_syntax,
      "config_format" => r.config_format,
      "transport_used" => r.transport_used,
      "secrets_masked" => r.secrets_masked,
      "external_revision_id" => r.external_revision_id,
      "yang_models" => r.yang_models,
      "scope_paths" => r.scope_paths,
      "parser_version" => r.parser_version,
      "content_hash" => r.content_hash,
      "stanza_count" => r.stanza_count,
      "retrieved_at" => r.retrieved_at,
      "last_verified_at" => r.last_verified_at
    }

    if include_body?, do: Map.put(base, "body", r.body), else: base
  end

  def capture_json(c) do
    %{
      "id" => c.id,
      "device_uid" => c.device_uid,
      "config_kind" => c.config_kind,
      "source" => c.source,
      "transport_used" => c.transport_used,
      "config_format" => c.config_format,
      "secrets_masked" => Map.get(c, :secrets_masked, false),
      "external_revision_id" => Map.get(c, :external_revision_id),
      "revision_id" => c.revision_id,
      "previous_revision_id" => c.previous_revision_id,
      "captured_at" => c.captured_at,
      "changed" => c.changed,
      "lines_added" => c.lines_added,
      "lines_removed" => c.lines_removed,
      "return_id" => c.return_id
    }
  end

  def stanza_json(s) do
    %{
      "id" => s.id,
      "revision_id" => s.revision_id,
      "device_uid" => s.device_uid,
      "stanza_kind" => s.stanza_kind,
      "stanza_key" => s.stanza_key,
      "parent_stanza_key" => s.parent_stanza_key,
      "ordinal" => s.ordinal,
      "line_start" => s.line_start,
      "line_end" => s.line_end,
      "body_hash" => s.body_hash,
      "body" => s.body,
      "yang_path" => s.yang_path,
      "config_format" => s.config_format,
      "facts" => s.facts
    }
  end

  def script_json(s) do
    %{
      "id" => s.id,
      "name" => s.name,
      "description" => s.description,
      "execution_kind" => s.execution_kind,
      "cli_template" => s.cli_template,
      "gnmi_operations" => s.gnmi_operations,
      "variables" => s.variables,
      "vendor_syntaxes" => s.vendor_syntaxes,
      "pre_backup" => s.pre_backup,
      "post_backup" => s.post_backup,
      "approval_required" => s.approval_required,
      "rollback_on_failure" => s.rollback_on_failure,
      "timeout_seconds" => s.timeout_seconds
    }
  end

  def diagnostic_json(d) do
    %{
      "id" => d.id,
      "name" => d.name,
      "description" => d.description,
      "execution_kind" => d.execution_kind,
      "cli_template" => d.cli_template,
      "gnmi_origin" => d.gnmi_origin,
      "gnmi_paths" => d.gnmi_paths,
      "gnmi_data_type" => d.gnmi_data_type,
      "gnmi_encoding" => d.gnmi_encoding,
      "variables" => d.variables,
      "vendor_syntaxes" => d.vendor_syntaxes,
      "timeout_seconds" => d.timeout_seconds
    }
  end

  def execution_json(e) do
    %{
      "id" => e.id,
      "kind" => e.kind,
      "state" => e.state,
      "script_id" => e.script_id,
      "diagnostic_id" => e.diagnostic_id,
      "restore_revision_id" => e.restore_revision_id,
      "target_query" => e.target_query,
      "vendor_syntax" => e.vendor_syntax,
      "canary_count" => e.canary_count,
      "max_concurrency" => e.max_concurrency,
      "rollback_on_failure" => e.rollback_on_failure,
      "started_at" => e.started_at,
      "completed_at" => e.completed_at,
      "error_summary" => e.error_summary,
      "inserted_at" => e.inserted_at
    }
  end

  def target_json(t) do
    transport_reason = get_in(Map.get(t, :metadata) || %{}, ["transport_reason"])

    %{
      "id" => t.id,
      "execution_id" => t.execution_id,
      "device_uid" => t.device_uid,
      "host" => t.host,
      "vendor_syntax" => t.vendor_syntax,
      "transport_used" => t.transport_used,
      "transport_reason" => transport_reason,
      "needs_gnmi_probe" => transport_reason == "auto_fallback_ssh_needs_probe",
      "config_format" => t.config_format,
      "rollback_paths" => t.rollback_paths,
      "dispatched_return_id" => t.dispatched_return_id,
      "dispatched_phase" => t.dispatched_phase,
      "dispatched_at" => t.dispatched_at,
      "reconciliation_snapshot_revision_id" => t.reconciliation_snapshot_revision_id,
      "is_canary" => t.is_canary,
      "state" => t.state,
      "return_id" => t.return_id,
      "attempt_count" => t.attempt_count,
      "pre_revision_id" => t.pre_revision_id,
      "post_revision_id" => t.post_revision_id,
      "output_body" => t.output_body,
      "redacted_trace" => t.redacted_trace,
      "last_error" => t.last_error,
      "started_at" => t.started_at,
      "completed_at" => t.completed_at
    }
  end
end
