defmodule ServiceRadarWebNGWeb.SnmpMibsLiveTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mibs
  alias ServiceRadarWebNGWeb.Settings.SnmpMibsLive

  @moduletag :db_free

  defp base_scope(role) do
    %Scope{user: %{id: "00000000-0000-4000-8000-000000000010", email: "op@example.com", role: role, timezone: "UTC"}}
  end

  test "MIB Browser renders forbidden alert without snmp.mibs.view" do
    html =
      render_component(&Mibs.render/1,
        flash: %{},
        current_scope: base_scope(:viewer),
        can_view?: false,
        can_manage?: false,
        search_query: "",
        tree_nodes: [],
        expanded_oids: MapSet.new(),
        children_by_parent: %{},
        search_results: %{objects: [], modules: []},
        selected_oid: nil,
        selected_object: nil,
        catalog_status: nil,
        error: nil,
        severity_form: Phoenix.Component.to_form(%{"severity" => "high", "reason" => ""}, as: :severity),
        allowed_severities: ~w(informational low medium high critical fatal)
      )

    assert html =~ "mib-browser-forbidden"
    assert html =~ "snmp.mibs.view"
  end

  test "MIB Browser renders object details, enumerations, and severity override form for managers" do
    obj = %{
      oid: "1.3.6.1.6.3.1.1.5.3",
      name: "linkDown",
      module_name: "SYNTH-IF-MIB",
      kind: "notification",
      severity: "high",
      severity_overridden: true,
      description: "Synthetic link down notification",
      syntax: "",
      access: "",
      status: "current",
      units: nil,
      display_hint: nil,
      enumerations: %{"1" => "up", "2" => "down"}
    }

    html =
      render_component(&Mibs.render/1,
        flash: %{},
        current_scope: base_scope(:admin),
        can_view?: true,
        can_manage?: true,
        search_query: "",
        tree_nodes: [%{oid: "1.3.6", name: "dod"}],
        expanded_oids: MapSet.new(),
        children_by_parent: %{},
        search_results: %{objects: [], modules: []},
        selected_oid: obj.oid,
        selected_object: obj,
        catalog_status: %{shipped: %{entry_count: 10}, operator: %{entry_count: 2}},
        error: nil,
        severity_form: Phoenix.Component.to_form(%{"severity" => "high", "reason" => "noise"}, as: :severity),
        allowed_severities: ~w(informational low medium high critical fatal)
      )

    assert html =~ "linkDown"
    assert html =~ "SYNTH-IF-MIB"
    assert html =~ "Synthetic link down notification"
    assert html =~ "mib-severity-form"
    assert html =~ "mib-severity-clear"
    assert html =~ "Shipped: 10 OIDs"
    assert html =~ "Operator: 2 OIDs"
  end

  test "SNMP MIB Uploads page renders forbidden state without manage permission and upload table when allowed" do
    forbidden_html =
      render_component(&SnmpMibsLive.render/1,
        flash: %{},
        current_scope: base_scope(:viewer),
        can_manage?: false,
        uploads: [],
        catalog_status: nil,
        error: nil,
        upload_form: Phoenix.Component.to_form(%{"filename" => "", "content" => ""}, as: :upload)
      )

    assert forbidden_html =~ "snmp-mibs-forbidden"
    assert forbidden_html =~ "settings.snmp_mibs.manage"

    allowed_html =
      render_component(&SnmpMibsLive.render/1,
        flash: %{},
        current_scope: base_scope(:admin),
        can_manage?: true,
        uploads: [
          %{
            id: "up-1",
            filename: "SYNTH-OP.mib",
            status: "compiled",
            module_count: 1,
            oid_count: 4,
            catalog_sha256: "abcdef0123456789"
          }
        ],
        catalog_status: nil,
        error: nil,
        upload_form: Phoenix.Component.to_form(%{"filename" => "", "content" => ""}, as: :upload)
      )

    assert allowed_html =~ "snmp-mib-upload-form"
    assert allowed_html =~ "SYNTH-OP.mib"
    assert allowed_html =~ "Activate"
    assert allowed_html =~ "snmp-mib-rollback-btn"
  end

  test "MIB Browser gates Walk Device button on can_walk? and renders translated walk results" do
    hidden_html =
      render_component(&Mibs.render/1,
        flash: %{},
        current_scope: base_scope(:viewer),
        can_view?: true,
        can_manage?: false,
        can_walk?: false,
        search_query: "",
        tree_nodes: [],
        expanded_oids: MapSet.new(),
        children_by_parent: %{},
        search_results: %{objects: [], modules: []},
        selected_oid: nil,
        selected_object: nil,
        catalog_status: nil,
        error: nil,
        severity_form: Phoenix.Component.to_form(%{"severity" => "high", "reason" => ""}, as: :severity),
        allowed_severities: ~w(informational low medium high critical fatal)
      )

    refute hidden_html =~ "mib-walk-toggle-btn"

    walk_state =
      Map.merge(ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkPanel.initial_state(), %{
        open?: true,
        selected_device: %{
          uid: "dev-synth-01",
          hostname: "example-switch-01",
          ip: "192.0.2.10",
          partition: "default",
          credential_configured?: false,
          snmp_version: nil
        },
        show_raw_oids: true,
        status: :completed,
        result: %{
          target_ip: "192.0.2.10",
          root_oid: "1.3.6.1.2.1.2.2",
          version: "v2c",
          duration_ms: 48,
          truncated: true,
          varbind_count: 1,
          varbinds: [
            %{
              oid: "1.3.6.1.2.1.2.2.1.8.7",
              module: "IF-MIB",
              name: "ifOperStatus",
              instance: "7",
              type: "INTEGER",
              raw_value: "2",
              display_value: "down (2)",
              units: nil,
              resolved: true
            }
          ]
        }
      })

    shown_html =
      render_component(&Mibs.render/1,
        flash: %{},
        current_scope: base_scope(:operator),
        can_view?: true,
        can_manage?: false,
        can_walk?: true,
        walk: walk_state,
        search_query: "",
        tree_nodes: [],
        expanded_oids: MapSet.new(),
        children_by_parent: %{},
        search_results: %{objects: [], modules: []},
        selected_oid: "1.3.6.1.2.1.2.2",
        selected_object: %{oid: "1.3.6.1.2.1.2.2", name: "ifTable"},
        catalog_status: nil,
        error: nil,
        severity_form: Phoenix.Component.to_form(%{"severity" => "high", "reason" => ""}, as: :severity),
        allowed_severities: ~w(informational low medium high critical fatal)
      )

    assert shown_html =~ "mib-walk-toggle-btn"
    assert shown_html =~ "mib-walk-panel"
    assert shown_html =~ "mib-walk-no-creds-alert"
    assert shown_html =~ "/settings/snmp"
    assert shown_html =~ "IF-MIB::ifOperStatus"
    assert shown_html =~ "down (2)"
    assert shown_html =~ ".1.3.6.1.2.1.2.2.1.8.7"
    assert shown_html =~ "Truncated"
    assert shown_html =~ "48 ms"
    assert shown_html =~ "mib-walk-copy-json"
    assert shown_html =~ "mib-walk-export-csv"
  end
end
