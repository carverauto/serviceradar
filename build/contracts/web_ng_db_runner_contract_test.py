"""Contract for the public Bazel query XML describing the guarded DB runner."""

import os
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NETWORKS_SHARD_PREFIX = "//elixir/web-ng:networks_live_db_test_"
ATLAS_SHARD_PREFIX = "//elixir/web-ng:topology_atlas_db_test_"
PLUGIN_TARGET = "//elixir/web-ng:plugin_config_cli_db_test"
PROVISION_TARGET = "//rust/integration-db:provision_generation_web_ng"
SHARED_FIXTURE_SOURCES = {
    "test/integration/camera_media_upload_db_test.exs",
    "test/phoenix/control_plane_addon_update_policy_db_test.exs",
    "test/phoenix/control_plane_archive_bindings_db_test.exs",
    "test/phoenix/control_plane_archive_qualifications_db_test.exs",
    "test/phoenix/control_plane_media_worker_grants_db_test.exs",
    "test/phoenix/control_plane_recording_configuration_db_test.exs",
    "test/phoenix/control_plane_settings_backup_db_test.exs",
    "test/phoenix/control_plane_init_authorities_db_test.exs",
    "test/phoenix/controllers/api/device_group_grant_controller_test.exs",
    "test/phoenix/live/device_live/device_group_scope_live_test.exs",
    "test/phoenix/live/settings/device_groups_live_test.exs",
    "test/phoenix/nvr_publication_db_test.exs",
    "test/app_domain/accounts_test.exs",
    "test/app_domain/admin_api/local_test.exs",
    "test/app_domain/authorization/permissions_test.exs",
    "test/app_domain/bootstrap/admin_user_test.exs",
    "test/app_domain/dashboards/authored_test.exs",
    "test/app_domain/dashboards/catalog_access_test.exs",
    "test/app_domain/dashboards/catalog_templates_transfer_test.exs",
    "test/app_domain/dashboards/dashboard_export_round_trip_db_test.exs",
    "test/app_domain/dashboards/first_party_packages_test.exs",
    "test/app_domain/dashboards/group_access_db_test.exs",
    "test/app_domain/dashboards/package_access_test.exs",
    "test/app_domain/dashboards/packages_test.exs",
    "test/app_domain/dashboards/private_access_db_test.exs",
    "test/app_domain/dashboards/report_import_db_test.exs",
    "test/app_domain/dashboards/report_jobs_test.exs",
    "test/app_domain/dashboards/system_reports_db_test.exs",
    "test/app_domain/edge/bundle_generator_test.exs",
    "test/app_domain/edge/gateway_certificate_issuer_test.exs",
    "test/app_domain/edge/onboarding_packages_test.exs",
    "test/app_domain/extension_fleet_db_test.exs",
    "test/app_domain/field_survey_dashboard_playlist_test.exs",
    "test/app_domain/field_survey_review_preferences_test.exs",
    "test/app_domain/fieldsurvey_raw_ingest_test.exs",
    "test/app_domain/infrastructure_test.exs",
    "test/app_domain/inventory_test.exs",
    "test/app_domain/jobs/refresh_trace_summaries_worker_test.exs",
    "test/app_domain/otel_services_access_db_test.exs",
    "test/app_domain/outbound_mail_settings_test.exs",
    "test/app_domain/plugins/addon_assignments_test.exs",
    "test/app_domain/plugins/addon_profiles_test.exs",
    "test/app_domain/plugins/assignments_test.exs",
    "test/app_domain/plugins/native_addon_importer_test.exs",
    "test/app_domain/plugins/package_policy_test.exs",
    "test/app_domain/plugins/packages_test.exs",
    "test/app_domain/rbac_test.exs",
    "test/app_domain/srql_param_types_test.exs",
    "test/app_domain/srql_plan_cache_mode_test.exs",
    "test/app_domain/tenant_usage_test.exs",
    "test/app_domain/topology/god_view_stream_test.exs",
    "test/app_domain/topology/runtime_supervision_test.exs",
    "test/phoenix/alert_actions_transaction_test.exs",
    "test/phoenix/auth/error_handler_test.exs",
    "test/phoenix/auth/guardian_test.exs",
    "test/phoenix/auth/hooks_test.exs",
    "test/phoenix/auth/jit_provisioning_test.exs",
    "test/phoenix/auth/sso_provisioning_test.exs",
    "test/phoenix/auth/token_revocation_test.exs",
    "test/phoenix/channels/dashboard_frame_channel_live_db_test.exs",
    "test/phoenix/channels/topology_tile_channel_live_db_test.exs",
    "test/phoenix/controllers/api/addon_fleet_controller_test.exs",
    "test/phoenix/controllers/api/addon_package_controller_test.exs",
    "test/phoenix/controllers/api/admin_authorization_test.exs",
    "test/phoenix/controllers/api/ansible_controller_controller_test.exs",
    "test/phoenix/controllers/api/api_docs_console_test.exs",
    "test/phoenix/controllers/api/api_endpoint_integration_test.exs",
    "test/phoenix/controllers/api/api_rate_limit_test.exs",
    "test/phoenix/controllers/api/ash_json_api_test.exs",
    "test/phoenix/controllers/api/authorization_settings_controller_test.exs",
    "test/phoenix/controllers/api/bmp_settings_controller_test.exs",
    "test/phoenix/controllers/api/camera_analysis_worker_controller_test.exs",
    "test/phoenix/controllers/api/camera_relay_session_controller_test.exs",
    "test/phoenix/controllers/api/camera_relay_stream_controller_test.exs",
    "test/phoenix/controllers/api/camera_relay_webrtc_controller_test.exs",
    "test/phoenix/controllers/api/camera_semantic_search_controller_db_test.exs",
    "test/phoenix/controllers/api/camera_snapshot_controller_db_test.exs",
    "test/phoenix/controllers/api/camera_timeline_controller_db_test.exs",
    "test/phoenix/controllers/api/collector_controller_test.exs",
    "test/phoenix/controllers/api/configuration_authentication_db_test.exs",
    "test/phoenix/controllers/api/configuration_lifecycle_db_test.exs",
    "test/phoenix/controllers/api/device_controller_test.exs",
    "test/phoenix/controllers/api/device_batch_facts_controller_test.exs",
    "test/phoenix/controllers/api/device_facts_controller_test.exs",
    "test/phoenix/controllers/api/device_import_controller_test.exs",
    "test/phoenix/controllers/api/device_remove_facts_controller_test.exs",
    "test/phoenix/controllers/api/device_source_fact_controller_test.exs",
    "test/phoenix/controllers/api/docs_search_db_test.exs",
    "test/phoenix/controllers/api/edge_controller_test.exs",
    "test/phoenix/controllers/api/edge_site_controller_test.exs",
    "test/phoenix/controllers/api/field_survey_stream_controller_test.exs",
    "test/phoenix/controllers/api/identity_controller_test.exs",
    "test/phoenix/controllers/api/managed_component_adoption_db_test.exs",
    "test/phoenix/controllers/api/network_credential_rule_controller_test.exs",
    "test/phoenix/controllers/api/network_credential_secret_controller_test.exs",
    "test/phoenix/controllers/api/notification_action_controller_test.exs",
    "test/phoenix/controllers/api/oauth_scope_authorization_db_test.exs",
    "test/phoenix/controllers/api/openapi_controller_test.exs",
    "test/phoenix/controllers/api/plugin_assignment_controller_test.exs",
    "test/phoenix/controllers/api/plugin_package_controller_test.exs",
    "test/phoenix/controllers/api/plugin_package_publish_scope_test.exs",
    "test/phoenix/controllers/api/proxmox_console_session_controller_test.exs",
    "test/phoenix/controllers/api/remote_access_desktop_target_controller_test.exs",
    "test/phoenix/controllers/api/rum_session_summary_db_test.exs",
    "test/phoenix/controllers/api/remote_access_file_transfer_controller_test.exs",
    "test/phoenix/controllers/api/remote_access_recording_controller_test.exs",
    "test/phoenix/controllers/api/remote_access_session_controller_test.exs",
    "test/phoenix/controllers/api/remote_access_target_intent_controller_test.exs",
    "test/phoenix/controllers/api/remote_desktop_webrtc_controller_test.exs",
    "test/phoenix/controllers/api/source_inventory_controller_test.exs",
    "test/phoenix/controllers/api/spatial_controller_test.exs",
    "test/phoenix/controllers/api/srql_catalog_controller_test.exs",
    "test/phoenix/controllers/api/topology_controller_test.exs",
    "test/phoenix/controllers/api/user_controller_test.exs",
    "test/phoenix/controllers/api/validation_run_controller_test.exs",
    "test/phoenix/controllers/auth_controller_test.exs",
    "test/phoenix/controllers/authored_dashboard_export_controller_test.exs",
    "test/phoenix/controllers/cli_auth_controller_test.exs",
    "test/phoenix/controllers/csp_report_controller_test.exs",
    "test/phoenix/controllers/dashboard_package_asset_controller_test.exs",
    "test/phoenix/controllers/dashboard_package_publish_controller_test.exs",
    "test/phoenix/controllers/dashboard_package_read_controller_test.exs",
    "test/phoenix/controllers/error_html_test.exs",
    "test/phoenix/controllers/error_json_test.exs",
    "test/phoenix/controllers/health_controller_test.exs",
    "test/phoenix/controllers/metrics_controller_test.exs",
    "test/phoenix/controllers/oauth_controller_test.exs",
    "test/phoenix/controllers/page_controller_test.exs",
    "test/phoenix/controllers/security_headers_test.exs",
    "test/phoenix/controllers/topology_snapshot_controller_test.exs",
    "test/phoenix/controllers/user_session_controller_test.exs",
    "test/phoenix/homepage_test.exs",
    "test/phoenix/identity/cli_auth_cleanup_worker_test.exs",
    "test/phoenix/live/admin/addon_fleet_live_test.exs",
    "test/phoenix/live/admin/addon_package_live_test.exs",
    "test/phoenix/live/admin/collector_live_test.exs",
    "test/phoenix/live/admin/dashboard_package_live_test.exs",
    "test/phoenix/live/admin/edge_package_live_test.exs",
    "test/phoenix/live/admin/job_live_authorization_test.exs",
    "test/phoenix/live/admin/plugin_package_live_test.exs",
    "test/phoenix/live/admin/plugin_repository_live_test.exs",
    "test/phoenix/live/agent_live/index_test.exs",
    "test/phoenix/live/agent_live/show_test.exs",
    "test/phoenix/live/alert_live/show_test.exs",
    "test/phoenix/live/analytics_live_test.exs",
    "test/phoenix/live/ansible_catalog_live_test.exs",
    "test/phoenix/live/ansible_launch_live_test.exs",
    "test/phoenix/live/ansible_operations_live_test.exs",
    "test/phoenix/live/auth_live/sign_in_test.exs",
    "test/phoenix/live/authored_dashboard_live_test.exs",
    "test/phoenix/live/authored_dashboard_visibility_live_test.exs",
    "test/phoenix/live/bmp_live/index_test.exs",
    "test/phoenix/live/camera_analysis_worker_live_test.exs",
    "test/phoenix/live/camera_lifecycle_live_test.exs",
    "test/phoenix/live/camera_recordings_live_test.exs",
    "test/phoenix/live/camera_relay_live_test.exs",
    "test/phoenix/live/camera_semantic_search_live_db_test.exs",
    "test/phoenix/live/camera_timeline_live_db_test.exs",
    "test/phoenix/live/cli_device_authorize_live_test.exs",
    "test/phoenix/live/cli_pkce_authorize_live_test.exs",
    "test/phoenix/live/cli_sessions_live_test.exs",
    "test/phoenix/live/dashboard_live/mtr_metrics_test.exs",
    "test/phoenix/live/dashboard_live/netflow_map_geo_test.exs",
    "test/phoenix/live/dashboard_live_test.exs",
    "test/phoenix/live/dashboard_package_live/show_test.exs",
    "test/phoenix/live/deduplication_live_test.exs",
    "test/phoenix/live/device_live/anomaly_capacity_data_db_test.exs",
    "test/phoenix/live/device_live/bulk_state_apply_db_test.exs",
    "test/phoenix/live/device_live/composite_list_filter_test.exs",
    "test/phoenix/live/device_live/composite_verdict_data_test.exs",
    "test/phoenix/live/device_live/device_state_data_test.exs",
    "test/phoenix/live/device_live/northbound_action_authorization_live_test.exs",
    "test/phoenix/live/device_live/software_tab_db_test.exs",
    "test/phoenix/live/device_live_test.exs",
    "test/phoenix/live/event_live/index_test.exs",
    "test/phoenix/live/event_live/show_test.exs",
    "test/phoenix/live/gateway_live_test.exs",
    "test/phoenix/live/interface_live_test.exs",
    "test/phoenix/live/log_live/alerts_bulk_test.exs",
    "test/phoenix/live/log_live/index_test.exs",
    "test/phoenix/live/log_live/netflows_test.exs",
    "test/phoenix/live/log_live/service_picker_test.exs",
    "test/phoenix/live/log_live/show_test.exs",
    "test/phoenix/live/metric_live/show_test.exs",
    "test/phoenix/live/metric_live/timestamp_rendering_test.exs",
    "test/phoenix/live/observability_health_live_test.exs",
    "test/phoenix/live/proxmox_console_live_test.exs",
    "test/phoenix/live/remote_access/application_live_test.exs",
    "test/phoenix/live/remote_access/rdp_live_test.exs",
    "test/phoenix/live/remote_access/ssh_live_test.exs",
    "test/phoenix/live/report_import_live_test.exs",
    "test/phoenix/live/scan_live_test.exs",
    "test/phoenix/live/security/threat_intel_live_test.exs",
    "test/phoenix/live/security_dashboard_routes_test.exs",
    "test/phoenix/live/security_diagnostics_show_test.exs",
    "test/phoenix/live/service_live_index_test.exs",
    "test/phoenix/live/settings/agents_releases_live_test.exs",
    "test/phoenix/live/settings/anomaly_detection_live_test.exs",
    "test/phoenix/live/settings/ansible_live_test.exs",
    "test/phoenix/live/settings/ansible_review_live_test.exs",
    "test/phoenix/live/settings/audit_events_live_test.exs",
    "test/phoenix/live/settings/audit_history_actor_test.exs",
    "test/phoenix/live/settings/audit_history_live_test.exs",
    "test/phoenix/live/settings/auth_users_authorization_test.exs",
    "test/phoenix/live/settings/auth_users_live_test.exs",
    "test/phoenix/live/settings/authentication_live_test.exs",
    "test/phoenix/live/settings/authorization_live_test.exs",
    "test/phoenix/live/settings/bmp_live_test.exs",
    "test/phoenix/live/settings/cli_auth_policy_live_test.exs",
    "test/phoenix/live/settings/cluster_live_test.exs",
    "test/phoenix/live/settings/composite_checks_live_test.exs",
    "test/phoenix/live/settings/composite_checks_visual_capture_test.exs",
    "test/phoenix/live/settings/device_enrichment_rules_live_test.exs",
    "test/phoenix/live/settings/endpoint_inventory_live_test.exs",
    "test/phoenix/live/settings/integrations_live_test.exs",
    "test/phoenix/live/settings/mtr_profiles_live_test.exs",
    "test/phoenix/live/settings/netflow_live_test.exs",
    "test/phoenix/live/settings/netperf_live_test.exs",
    "test/phoenix/live/settings/network_credential_rules_live_test.exs",
    "test/phoenix/live/settings/networks_live_criteria_test.exs",
    "test/phoenix/live/settings/networks_live_test.exs",
    "test/phoenix/live/settings/notifications_authorization_test.exs",
    "test/phoenix/live/settings/notifications_editors_test.exs",
    "test/phoenix/live/settings/notifications_extensibility_test.exs",
    "test/phoenix/live/settings/notifications_live_test.exs",
    "test/phoenix/live/settings/notifications_provider_upload_test.exs",
    "test/phoenix/live/settings/prefix_tags_live_test.exs",
    "test/phoenix/live/settings/rbac_live_test.exs",
    "test/phoenix/live/settings/recording_live_db_test.exs",
    "test/phoenix/live/settings/remote_access_desktop_targets_live_test.exs",
    "test/phoenix/live/settings/remote_access_host_keys_live_test.exs",
    "test/phoenix/live/settings/remote_access_recordings_live_test.exs",
    "test/phoenix/live/settings/rules_live_test.exs",
    "test/phoenix/live/settings/snmp_profiles_live/profile_lifecycle_test.exs",
    "test/phoenix/live/settings/snmp_profiles_live/provenance_test.exs",
    "test/phoenix/live/settings/snmp_profiles_live/target_preview_test.exs",
    "test/phoenix/live/settings/snmp_profiles_live_test.exs",
    "test/phoenix/live/settings/sysmon_profiles_live_test.exs",
    "test/phoenix/live/settings/telemetry_onboarding_live_test.exs",
    "test/phoenix/live/settings/threat_intel_live_test.exs",
    "test/phoenix/live/settings/user_groups_live_test.exs",
    "test/phoenix/live/settings/visibility_profiles_live_test.exs",
    "test/phoenix/live/settings/vulnerability_service_live_test.exs",
    "test/phoenix/live/settings/zen_rule_editor_live_test.exs",
    "test/phoenix/live/topology_live_test.exs",
    "test/phoenix/live/trace_live/show_test.exs",
    "test/phoenix/live/user_live/api_credentials_test.exs",
    "test/phoenix/live/user_live/settings_test.exs",
    "test/phoenix/live/web_property_live_test.exs",
    "test/phoenix/mcp_oauth_reauthorize_db_test.exs",
    "test/phoenix/mcp_oauth_rebind_refresh_db_test.exs",
    "test/phoenix/mcp_oauth_test.exs",
    "test/phoenix/mcp_test.exs",
    "test/phoenix/mobile_oauth_rotation_db_test.exs",
    "test/phoenix/mobile_oauth_test.exs",
    "test/phoenix/oauth_access_deadline_db_test.exs",
    "test/phoenix/oauth_access_last_second_db_test.exs",
    "test/phoenix/oauth_authorization_rollback_db_test.exs",
    "test/phoenix/oauth_consent_completed_request_db_test.exs",
    "test/phoenix/oauth_consent_disconnected_db_test.exs",
    "test/phoenix/oauth_idp_lease_release_db_test.exs",
    "test/phoenix/oauth_idp_token_claim_db_test.exs",
    "test/phoenix/oauth_idp_unanswered_db_test.exs",
    "test/phoenix/oauth_logout_rebind_db_test.exs",
    "test/phoenix/oauth_rebind_full_binding_db_test.exs",
    "test/phoenix/oauth_rebind_session_db_test.exs",
    "test/phoenix/oauth_refresh_client_id_db_test.exs",
    "test/phoenix/oauth_refresh_expiry_db_test.exs",
    "test/phoenix/oauth_revoke_access_token_db_test.exs",
    "test/phoenix/oauth_revoke_spent_tokens_db_test.exs",
    "test/phoenix/plugs/gateway_auth_policy_test.exs",
    "test/phoenix/settings/pending_approvals_test.exs",
    "test/phoenix/user_auth_test.exs",
    "test/property/api_device_controller_property_test.exs",
    "test/serviceradar/edge/onboarding_package_test.exs",
    "test/serviceradar/identity/policy_test.exs",
    "test/serviceradar/identity/timezone_migration_db_test.exs",
    "test/serviceradar/identity/timezone_preference_test.exs",
    "test/serviceradar/identity_policies_test.exs",
    "test/serviceradar/infrastructure/agent_test.exs",
    "test/serviceradar/infrastructure/gateway_test.exs",
    "test/serviceradar/infrastructure/partition_test.exs",
    "test/serviceradar/inventory/device_test.exs",
    "test/serviceradar/monitoring/alert_test.exs",
    "test/serviceradar/monitoring/service_check_test.exs",
    "test/serviceradar/oban/ash_oban_triggers_test.exs",
    "test/serviceradar/observability/service_state_registry_consistency_test.exs",
    "test/serviceradar/observability/service_state_registry_test.exs",
    "test/serviceradar_web_ng/devices/manual_device_creator_test.exs",
    "test/serviceradar_web_ng/topology/god_view_device_page_test.exs",
    "test/serviceradar_web_ng_web/channels/camera_relay_stream_handler_test.exs",
    "test/serviceradar_web_ng_web/live/diagnostics_live/mtr_compare_test.exs",
    "test/serviceradar_web_ng_web/live/diagnostics_live/mtr_data_test.exs",
    "test/serviceradar_web_ng_web/live/flows/attributed_live_test.exs",
}

def evaluated_rules(query_path):
    """Map each rule in the evaluated query to its attribute nodes."""
    rules = {}
    for rule in ET.parse(query_path).findall("rule"):
        rules[rule.attrib["name"]] = {
            child.attrib["name"]: child for child in rule if "name" in child.attrib
        }
    return rules


def values(attributes, name):
    return [item.attrib["value"] for item in attributes[name]]


def env(attributes):
    return {pair[0].attrib["value"]: pair[1].attrib["value"] for pair in attributes["env"]}


class WebNgDbRunnerContractTest(unittest.TestCase):
    def setUp(self):
        self.rules = evaluated_rules(
            os.environ.get("WEB_DB_TARGET_QUERY", ROOT / "build/contracts/web_ng_db_target_query")
        )
        self.networks = sorted(name for name in self.rules if name.startswith(NETWORKS_SHARD_PREFIX))
        self.atlas = sorted(name for name in self.rules if name.startswith(ATLAS_SHARD_PREFIX))

    def test_networks_shards_partition_the_shared_fixture_sources(self):
        self.assertGreater(len(self.networks), 1)
        seen = set()
        for name in self.networks:
            with self.subTest(shard=name):
                attributes = self.rules[name]
                srcs = {value.removeprefix("//elixir/web-ng:") for value in values(attributes, "srcs")}
                self.assertTrue(srcs, "a shard selects no sources")
                self.assertFalse(srcs & seen, "a source runs in two shards")
                seen |= srcs
                shard_env = env(attributes)
                self.assertEqual(shard_env["SERVICERADAR_REQUIRE_DB_TESTS"], "1")
                self.assertEqual(shard_env["SERVICERADAR_TEST_DATABASE_OWNERSHIP_TIMEOUT_MS"], "600000")
                self.assertEqual(shard_env["TEST_CNPG_POOL_SIZE"], "8")
                self.assertTrue({"integration_test", "manual"}.issubset(values(attributes, "tags")))
                self.assertIn("test/db/networks_live_db_test_helper.exs", values(attributes, "elixir_opts"))
                self.assertTrue({
                    "//build:run_id_file",
                    "//config/environments:ci_binpb",
                    "//elixir/serviceradar_core:test/db/integration_env.exs",
                    "//elixir/serviceradar_core:test/db/integration_env_config.exs",
                    "//elixir/serviceradar_core:test/db/fixture_config.exs",
                    "//elixir/serviceradar_core:config/test_database_guard.exs",
                }.issubset(values(attributes, "data")))
                self.assertTrue(any(value.endswith("//:incompatible") for value in values(attributes, "target_compatible_with")))
        self.assertEqual(seen, SHARED_FIXTURE_SOURCES)

    def test_every_web_ng_database_target_owns_a_distinct_provisioned_clone(self):
        """BazelCI runs these targets in one invocation, so no two may share a database."""
        self.assertGreater(len(self.atlas), 1)
        owners = self.networks + self.atlas + [PLUGIN_TARGET]
        shards = [env(self.rules[name])["SERVICERADAR_TEST_DB_SHARD"] for name in owners]
        self.assertEqual(len(shards), len(set(shards)), dict(zip(owners, shards)))
        provisioned = env(self.rules[PROVISION_TARGET])["SERVICERADAR_TEST_DB_SHARDS"].split(",")
        self.assertEqual(sorted(shards), sorted(provisioned))


if __name__ == "__main__":
    unittest.main()
