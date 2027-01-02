defmodule ServiceRadar.NetworkConfig.Orchestrator.DispatchErrors do
  @moduledoc """
  Classifies NCM target dispatch errors as permanent (fail fast without retry)
  versus transient (eligible for bounded retry).
  """

  @permanent_atom_errors MapSet.new(~w(
    no_ncm_addon_assignment missing_target_agent no_matching_credential_rule
    credential_rule_disabled credential_rule_scope_mismatch credential_rule_target_mismatch
    credential_rule_not_found missing_credential_username missing_credential_password
    missing_credential_private_key missing_gnmi_credentials missing_gnmi_client_certificate
    invalid_envelope_key payload_too_large rollback_payload_too_large plaintext_secrets_forbidden
    missing_address missing_return_id missing_template_snapshot invalid_secret_variables_json
    missing_restore_revision_id missing_script_id missing_diagnostic_id
    rollback_requires_pre_backup gnmi_capabilities_missing no_matching_gnmi_credential_rule
    no_matching_gnmi_config_credential gnmi_write_not_eligible gnmi_read_not_verified
    gnmi_eligibility_unknown gnmi_probe_failed gnmi_unverified_tls_forbidden
    malformed_pre_backup_snapshot unresolvable_pre_backup_snapshot empty_rollback_targets
    invalid_rollback_target missing_gnmi_rollback_paths unsupported_cli_restore_format
    cannot_restore_masked_revision
  )a)

  @permanent_tuple_tags MapSet.new(~w(
    secret_variables_decrypt_failed revision_device_mismatch revision_vendor_mismatch
    unexpected_stream unsupported_vendor_syntax unsupported_config_kind_for_vendor
    unsupported_restore_vendor restore_requires_staged_replace unsupported_restore_format
    restore_body_too_large restore_payload_too_large unsupported_auth_method
    unsupported_credential_provider credential_rule_purpose_mismatch
    credential_rule_port_not_allowed invalid_config_kind gnmi_encoding_not_supported
    gnmi_model_not_supported gnmi_endpoint_mismatch gnmi_origin_not_verified
    gnmi_path_not_verified incomplete_pre_backup_snapshot
    invalid_gnmi_tls_mode invalid_gnmi_origin unsupported_transport unsupported_gnmi_operation
  )a)

  @spec permanent?(term()) :: boolean()
  def permanent?(reason) when is_atom(reason), do: MapSet.member?(@permanent_atom_errors, reason)

  def permanent?(reason) when is_tuple(reason) and tuple_size(reason) >= 2,
    do: MapSet.member?(@permanent_tuple_tags, elem(reason, 0))

  def permanent?(errs) when is_list(errs), do: true
  def permanent?(_), do: false
end
