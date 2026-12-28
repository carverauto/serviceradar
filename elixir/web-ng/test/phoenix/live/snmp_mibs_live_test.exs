defmodule ServiceRadarWebNGWeb.SnmpMibsLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mibs
  alias ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkEvents
  alias ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkPanel
  alias ServiceRadarWebNGWeb.Settings.SnmpMibsLive

  @moduletag :db_free

  defmodule FakeWalk do
    @moduledoc false
    def list_walkable_devices(_scope, _query, _opts) do
      {:ok,
       [
         %{
           uid: "dev-synth-01",
           hostname: "example-switch-01",
           ip: "192.0.2.10",
           partition: "default",
           agent_id: "agent-synth-01",
           credential_configured?: true,
           snmp_version: "v2c",
           credential_source: "profile",
           profile_name: "Default"
         }
       ]}
    end

    def get_walkable_device(_scope, "dev-synth-01") do
      {:ok,
       %{
         uid: "dev-synth-01",
         hostname: "example-switch-01",
         ip: "192.0.2.10",
         partition: "default",
         agent_id: "agent-synth-01",
         credential_configured?: true,
         snmp_version: "v2c",
         credential_source: "profile",
         profile_name: "Default"
       }}
    end

    def get_walkable_device(_scope, _uid), do: {:error, :device_not_found}

    def start_walk(_scope, %{"device_uid" => "dev-offline"}), do: {:error, {:agent_offline, "agent-stale-01"}}
  end

  defmodule FakeMibLibrary do
    @moduledoc false
    def catalog_status(_scope), do: {:ok, %{shipped: %{entry_count: 1}, operator: nil}}
    def tree_children(_scope, _parent, _opts), do: {:ok, []}
    def get_object(_scope, _oid), do: {:error, :not_found}
  end

  defp with_env(key, mod, fun) do
    old = Application.get_env(:serviceradar_web_ng, key)
    Application.put_env(:serviceradar_web_ng, key, mod)

    try do
      fun.()
    after
      if is_nil(old),
        do: Application.delete_env(:serviceradar_web_ng, key),
        else: Application.put_env(:serviceradar_web_ng, key, old)
    end
  end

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

  test "SNMP MIB Uploads page mounts without reserved assign error and renders table" do
    socket = %Socket{
      assigns: %{__changed__: %{}, flash: %{}, current_scope: base_scope(:admin)}
    }

    assert {:ok, mounted} = SnmpMibsLive.mount(%{}, %{}, socket)
    assert mounted.assigns.mib_uploads == []
    mounted_html = render_component(&SnmpMibsLive.render/1, mounted.assigns)
    assert mounted_html =~ "snmp-mib-uploads-empty"

    forbidden_html =
      render_component(&SnmpMibsLive.render/1,
        flash: %{},
        current_scope: base_scope(:viewer),
        can_manage?: false,
        mib_uploads: [],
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
        mib_uploads: [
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
      Map.merge(MibWalkPanel.initial_state(), %{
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
          agent_id: "agent-synth-01",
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
    assert shown_html =~ "agent-synth-01"
    assert shown_html =~ "mib-walk-copy-json"
    assert shown_html =~ "mib-walk-export-csv"
  end

  test "MibWalkPanel shows device-loading and walk-running spinner states" do
    loading_devices_walk = Map.merge(MibWalkPanel.initial_state(), %{open?: true, loading_devices?: true})

    loading_devices_html =
      render_component(&MibWalkPanel.panel/1,
        walk: loading_devices_walk,
        selected_oid: nil,
        selected_object: nil
      )

    assert loading_devices_html =~ "mib-walk-devices-loading"
    assert loading_devices_html =~ "Loading devices"

    running_walk =
      Map.merge(MibWalkPanel.initial_state(), %{
        open?: true,
        status: :running,
        root_oid: "1.3.6.1.2.1.1",
        elapsed_ms: 2_400,
        selected_device: %{
          uid: "dev-synth-01",
          hostname: "example-switch-01",
          ip: "192.0.2.10",
          partition: "default",
          credential_configured?: true,
          snmp_version: "v2c"
        }
      })

    running_html =
      render_component(&MibWalkPanel.panel/1,
        walk: running_walk,
        selected_oid: "1.3.6.1.2.1.1",
        selected_object: nil
      )

    assert running_html =~ "mib-walk-loading"
    assert running_html =~ "example-switch-01 (192.0.2.10)"
    assert running_html =~ "1.3.6.1.2.1.1"
    assert running_html =~ "2.4s"
  end

  test "walk events open panel asynchronously, format offline agent error, and preserve device_uid" do
    with_env(:snmp_walk_module, FakeWalk, fn ->
      with_env(:snmp_mib_library_module, FakeMibLibrary, fn ->
        socket = %Socket{
          assigns: %{
            __changed__: %{},
            flash: %{},
            current_scope: base_scope(:operator),
            can_view?: true,
            can_manage?: false,
            can_walk?: true,
            selected_oid: "1.3.6.1.2.1.1",
            context_device_uid: nil,
            walk: MibWalkEvents.initial_state()
          },
          transport_pid: self()
        }

        opened = MibWalkEvents.toggle_panel(socket)
        assert opened.assigns.walk.open? == true
        assert opened.assigns.walk.loading_devices? == true
        assert_received {:load_walk_devices, ""}

        loaded = MibWalkEvents.finish_loading_devices(opened, "")
        assert loaded.assigns.walk.loading_devices? == false
        assert [%{uid: "dev-synth-01"}] = loaded.assigns.walk.devices

        offline_socket =
          put_in(loaded.assigns.walk.selected_device, %{
            uid: "dev-offline",
            hostname: "offline-host",
            ip: "192.0.2.99",
            partition: "default",
            credential_configured?: true,
            snmp_version: "v2c"
          })

        errored = MibWalkEvents.run_walk(offline_socket, %{"root_oid" => "1.3.6.1.2.1.1"})
        assert errored.assigns.walk.error == "Agent agent-stale-01 is offline and cannot execute an SNMP walk."
        refute errored.assigns.walk.error =~ "{:agent_offline"

        {:noreply, preselected} =
          Mibs.handle_params(%{"device_uid" => "dev-synth-01", "oid" => "1.3.6.1.2.1.1"}, "/diagnostics/mibs", socket)

        assert preselected.assigns.context_device_uid == "dev-synth-01"
        assert preselected.assigns.walk.selected_device.uid == "dev-synth-01"

        {:noreply, patched} = Mibs.handle_event("select_oid", %{"oid" => "1.3.6.1.2.1.2"}, preselected)
        assert {:live, :patch, %{to: patch_to}} = patched.redirected
        assert patch_to =~ "oid=1.3.6.1.2.1.2"
        assert patch_to =~ "device_uid=dev-synth-01"
      end)
    end)
  end
end
