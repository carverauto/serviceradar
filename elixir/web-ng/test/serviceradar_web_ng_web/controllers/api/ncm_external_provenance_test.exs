defmodule ServiceRadarWebNGWeb.Api.NcmExternalProvenanceTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadarWebNG.Ncm.Queries
  alias ServiceRadarWebNGWeb.Api.NcmController.Presenters
  alias ServiceRadarWebNGWeb.NcmLive.BackupsComponents
  alias ServiceRadarWebNGWeb.NcmLive.CapabilitiesComponents
  alias ServiceRadarWebNGWeb.NcmLive.ProfilesComponents
  alias ServiceRadarWebNGWeb.OpenAPI.NcmSpec

  @moduletag :db_free

  defp view_scope do
    %{
      user: %{id: Ash.UUIDv7.generate(), role: :admin},
      permissions: MapSet.new(["ncm.configs.view", "ncm.configs.restore", "ncm.scripts.execute"])
    }
  end

  test "presenters expose external provenance on revisions, captures, and profiles" do
    rev = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:leaf-01.example.net",
      source: "wasm:opentext-nom",
      config_kind: :running,
      vendor_syntax: "arista_eos",
      config_format: "cli_text",
      transport_used: "external_ncm",
      secrets_masked: true,
      external_revision_id: "998123",
      yang_models: [],
      scope_paths: [],
      parser_version: "network_config_v2",
      content_hash: "abcdef0123456789abcdef",
      stanza_count: 4,
      retrieved_at: ~U[2027-01-02 00:00:00Z],
      last_verified_at: ~U[2027-01-02 00:00:00Z]
    }

    rev_json = Presenters.revision_json(rev, false)
    assert rev_json["transport_used"] == "external_ncm"
    assert rev_json["secrets_masked"] == true
    assert rev_json["external_revision_id"] == "998123"

    capture = %Capture{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:leaf-01.example.net",
      config_kind: :running,
      source: "wasm:opentext-nom",
      transport_used: "external_ncm",
      config_format: "cli_text",
      secrets_masked: true,
      external_revision_id: "998123",
      revision_id: rev.id,
      previous_revision_id: nil,
      captured_at: ~U[2027-01-02 00:00:00Z],
      changed: false,
      lines_added: 0,
      lines_removed: 0,
      return_id: nil
    }

    cap_json = Presenters.capture_json(capture)
    assert cap_json["transport_used"] == "external_ncm"
    assert cap_json["secrets_masked"] == true
    assert cap_json["external_revision_id"] == "998123"

    profile = %Profile{
      id: Ash.UUIDv7.generate(),
      name: "core-ssh",
      description: "Core switches",
      enabled: true,
      target_query: "in:devices role:core",
      vendor_syntax: "arista_eos",
      config_kinds: ["running"],
      schedule_cron: "0 */6 * * *",
      transport: "ssh",
      port: 22,
      gnmi_encoding: "json_ietf",
      gnmi_origin: "openconfig",
      gnmi_paths: ["/"],
      gnmi_tls_mode: "mtls",
      gnmi_port: nil,
      gnmi_server_name: nil,
      gnmi_write_enabled: false,
      supersede_external_ncm: true,
      timeout_seconds: 60,
      last_run_at: nil
    }

    assert Presenters.profile_json(profile)["supersede_external_ncm"] == true
  end

  test "Queries rejects unsupported sort and malformed secrets_masked boolean values" do
    scope = view_scope()

    assert {:error, {:invalid_sort_by, "bogus"}} =
             Queries.list_revisions(scope, sort_by: "bogus")

    assert {:error, {:invalid_sort_dir, "sideways"}} =
             Queries.list_revisions(scope, sort_by: "external_revision_id", sort_dir: "sideways")

    assert {:error, {:invalid_secrets_masked, "TRUE"}} =
             Queries.list_revisions(scope, secrets_masked: "TRUE")

    assert {:error, {:invalid_secrets_masked, "yes"}} =
             Queries.list_captures(scope, secrets_masked: "yes")
  end

  test "OpenAPI NcmSpec documents revision sort params and typed response schemas" do
    paths = NcmSpec.paths()
    schemas = NcmSpec.schemas()

    rev_get = get_in(paths, ["/api/v1/ncm/revisions", "get"])
    param_names = Enum.map(rev_get["parameters"], & &1["name"])
    assert "transport_used" in param_names
    assert "secrets_masked" in param_names
    assert "external_revision_id" in param_names
    assert "sort_by" in param_names
    assert "sort_dir" in param_names

    assert get_in(rev_get, ["responses", "200", "content", "application/json", "schema", "$ref"]) ==
             "#/components/schemas/NcmRevisionListResponse"

    rev_props = get_in(schemas, ["NcmRevision", "properties"])
    assert rev_props["secrets_masked"]["type"] == "boolean"
    assert rev_props["external_revision_id"]["type"] == "string"
    assert "external_ncm" in rev_props["transport_used"]["enum"]

    cap_props = get_in(schemas, ["NcmCapture", "properties"])
    assert cap_props["secrets_masked"]["type"] == "boolean"
    assert cap_props["external_revision_id"]["type"] == "string"

    profile_props = get_in(schemas, ["NcmProfile", "properties"])
    assert profile_props["supersede_external_ncm"]["type"] == "boolean"
  end

  test "LiveView components render filter/sort controls, detail provenance, masked restore guard, and profile cut-over toggle without create form" do
    rev = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:leaf-01.example.net",
      source: "wasm:opentext-nom",
      config_kind: :running,
      vendor_syntax: "arista_eos",
      config_format: "cli_text",
      transport_used: "external_ncm",
      secrets_masked: true,
      external_revision_id: "998123",
      yang_models: [],
      scope_paths: [],
      parser_version: "network_config_v2",
      content_hash: "abcdef0123456789abcdef",
      stanza_count: 4,
      retrieved_at: ~U[2027-01-02 00:00:00Z],
      last_verified_at: ~U[2027-01-02 00:00:00Z]
    }

    unmasked = %{rev | id: Ash.UUIDv7.generate(), secrets_masked: false}

    badge_html =
      render_component(&CapabilitiesComponents.transport_badge/1,
        transport_used: "external_ncm",
        config_format: "cli_text",
        source: "wasm:opentext-nom"
      )

    assert badge_html =~ "Wasm: opentext-nom"

    backups_html =
      render_component(&BackupsComponents.backups_panel/1,
        revisions: [rev, unmasked],
        selected_revision: rev,
        stanzas: [],
        can_restore: true
      )

    doc = LazyHTML.from_fragment(backups_html)
    assert Enum.count(LazyHTML.query(doc, "#ncm-revision-filter-form")) == 1
    assert Enum.count(LazyHTML.query(doc, "#ncm-selected-revision-provenance")) == 1
    assert Enum.count(LazyHTML.query(doc, "[data-detail-badge='secrets-masked']")) == 1
    assert Enum.count(LazyHTML.query(doc, "button[disabled]")) == 1
    assert Enum.count(LazyHTML.query(doc, ~s|button[phx-click="restore_revision"]|)) == 1
    assert backups_html =~ "ext: 998123"
    assert backups_html =~ "wasm:opentext-nom"

    profile = %Profile{
      id: Ash.UUIDv7.generate(),
      name: "core-ssh",
      target_query: "in:devices role:core",
      vendor_syntax: "arista_eos",
      config_kinds: ["running"],
      schedule_cron: "0 */6 * * *",
      transport: "ssh",
      supersede_external_ncm: true
    }

    profiles_html =
      render_component(&ProfilesComponents.profiles_panel/1,
        profiles: [{"profiles-#{profile.id}", profile}],
        can_manage: true
      )

    profiles_doc = LazyHTML.from_fragment(profiles_html)
    assert Enum.count(LazyHTML.query(profiles_doc, "tbody#ncm-profiles[phx-update='stream']")) == 1
    assert Enum.count(LazyHTML.query(profiles_doc, "#profiles-#{profile.id}")) == 1
    assert Enum.count(LazyHTML.query(profiles_doc, "#ncm-toggle-supersede-#{profile.id}")) == 1
    assert Enum.empty?(LazyHTML.query(profiles_doc, "#ncm-profile-form"))
    assert profiles_html =~ "Supersedes External NCM"
  end
end
