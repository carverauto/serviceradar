defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema do
  @moduledoc false

  def schema_version, do: "1.0"

  def ocsf_vulnerability_finding_class_uid, do: 2002

  def ocsf_detection_finding_class_uid, do: 2004

  def ocsf_findings_category_uid, do: 2

  def ocsf_vulnerability_finding_type_uid, do: 200_201

  def ocsf_vulnerability_finding_close_type_uid, do: 200_203

  def ocsf_detection_finding_type_uid, do: 200_401

  def ocsf_create_activity_id, do: 1

  def ocsf_event_conflict_target, do: [:time, :id]

  def occurrence_key, do: :__alert_evaluation_occurrence_id__

  def source_key, do: :__alert_evaluation_source__

  def delivered_envelope_key, do: "__delivered_event_id__"

  def ocsf_event_replace_fields,
    do: [
      :class_uid,
      :category_uid,
      :type_uid,
      :activity_id,
      :activity_name,
      :severity_id,
      :severity,
      :message,
      :status_id,
      :status,
      :status_code,
      :status_detail,
      :metadata,
      :observables,
      :trace_id,
      :span_id,
      :actor,
      :device,
      :src_endpoint,
      :dst_endpoint,
      :log_name,
      :log_provider,
      :log_level,
      :log_version,
      :unmapped,
      :raw_data
    ]
end
