defmodule ServiceRadarWebNGWeb.Api.SnmpMibControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.SnmpMibController
  alias ServiceRadarWebNGWeb.LogLive.SnmpTrapPanel

  @moduletag :db_free

  defmodule FakeMibLibrary do
    @moduledoc false
    def catalog_status(_scope), do: {:ok, %{shipped: %{entry_count: 3}, operator: nil}}
    def tree_children(_scope, nil, _opts), do: {:ok, [%{oid: "1.3.6", name: "dod", kind: "node"}]}

    def search(_scope, "link", _opts),
      do: {:ok, %{objects: [%{oid: "1.3.6.1.6.3.1.1.5.3", name: "linkDown"}], modules: []}}

    def get_object(_scope, "1.3.6.1.6.3.1.1.5.3"),
      do: {:ok, %{oid: "1.3.6.1.6.3.1.1.5.3", name: "linkDown", severity: "high"}}

    def get_object(_scope, _oid), do: {:error, :not_found}
    def list_uploads(_scope), do: {:ok, [%{id: "u1", filename: "SYNTH.mib", status: "compiled"}]}
    def upload_and_compile(_scope, %{"content" => _}), do: {:ok, %{id: "u2", filename: "SYNTH.mib", status: "compiled"}}
    def upload_and_compile(_scope, _), do: {:error, :no_files}
    def activate_upload(_scope, "u1"), do: {:ok, %{id: "u1", status: "active"}}
    def activate_upload(_scope, _), do: {:error, :invalid_upload_state}
    def remove_upload(_scope, "u1"), do: {:ok, %{id: "u1", status: "removed"}}
    def rollback_operator_layer(_scope), do: {:ok, %{"sha256" => "prevsha"}}
    def set_severity_override(_scope, oid, "critical", _opts), do: {:ok, %{oid: oid, severity: "critical"}}
    def set_severity_override(_scope, _oid, _bad, _opts), do: {:error, :invalid_severity}
    def clear_severity_override(_scope, _oid), do: :ok
  end

  setup do
    old = Application.get_env(:serviceradar_web_ng, :snmp_mib_library_module)
    Application.put_env(:serviceradar_web_ng, :snmp_mib_library_module, FakeMibLibrary)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:serviceradar_web_ng, :snmp_mib_library_module),
        else: Application.put_env(:serviceradar_web_ng, :snmp_mib_library_module, old)
    end)

    scope = %Scope{user: %{id: "00000000-0000-4000-8000-000000000001", role: :admin}}
    %{conn: assign(build_conn(), :current_scope, scope)}
  end

  test "returns 401 when unauthenticated" do
    conn = SnmpMibController.tree(build_conn(), %{})
    assert %{"error" => "unauthorized"} = json_response(conn, 401)
  end

  test "serves tree, search, object detail, and 404 for unknown OID", %{conn: conn} do
    assert %{"data" => [%{"name" => "dod"}]} = json_response(SnmpMibController.tree(conn, %{}), 200)

    assert %{"data" => %{"objects" => [%{"name" => "linkDown"}]}} =
             json_response(SnmpMibController.search(conn, %{"q" => "link"}), 200)

    assert %{"data" => %{"name" => "linkDown", "severity" => "high"}} =
             json_response(SnmpMibController.show_object(conn, %{"oid" => "1.3.6.1.6.3.1.1.5.3"}), 200)

    assert %{"error" => "not_found"} =
             json_response(SnmpMibController.show_object(conn, %{"oid" => "1.999.1"}), 404)
  end

  test "serves upload lifecycle and severity override endpoints", %{conn: conn} do
    assert %{"data" => [%{"id" => "u1"}]} = json_response(SnmpMibController.list_uploads(conn, %{}), 200)

    assert %{"data" => %{"id" => "u2"}} =
             json_response(SnmpMibController.create_upload(conn, %{"content" => "MIB"}), 201)

    assert %{"error" => "no_files"} = json_response(SnmpMibController.create_upload(conn, %{}), 400)

    assert %{"data" => %{"status" => "active"}} =
             json_response(SnmpMibController.activate_upload(conn, %{"id" => "u1"}), 200)

    assert %{"data" => %{"sha256" => "prevsha"}} =
             json_response(SnmpMibController.rollback_upload(conn, %{}), 200)

    assert %{"data" => %{"status" => "removed"}} =
             json_response(SnmpMibController.delete_upload(conn, %{"id" => "u1"}), 200)

    assert %{"data" => %{"severity" => "critical"}} =
             json_response(
               SnmpMibController.put_severity(conn, %{"oid" => "1.3.6.1.6.3.1.1.5.3", "severity" => "critical"}),
               200
             )

    assert %{"error" => "invalid_severity"} =
             json_response(
               SnmpMibController.put_severity(conn, %{"oid" => "1.3.6.1.6.3.1.1.5.3", "severity" => "bogus"}),
               400
             )

    resp = SnmpMibController.delete_severity(conn, %{"oid" => "1.3.6.1.6.3.1.1.5.3"})
    assert resp.status == 204
  end

  test "SnmpTrapPanel renders translated trap name, varbinds, raw OID toggle, and keeps redaction" do
    trap_view = %{
      trap_name: "linkDown",
      module: "SYNTH-IF-MIB",
      trap_oid: "1.3.6.1.6.3.1.1.5.3",
      resolved?: true,
      partial?: false,
      severity: "high",
      device_uid: "dev-synth-01",
      varbinds: [
        %{
          "oid" => "1.3.6.1.2.1.2.2.1.8.7",
          "name" => "ifOperStatus",
          "instance" => "7",
          "display_value" => "down (2)",
          "value" => "INTEGER: 2"
        },
        %{
          "oid" => "1.3.6.1.6.3.18.1.4.0",
          "name" => "snmpTrapCommunity",
          "instance" => "0",
          "display_value" => "[REDACTED]",
          "value" => "[REDACTED]"
        }
      ]
    }

    html = render_component(&SnmpTrapPanel.panel/1, log: %{}, trap_view: trap_view, show_raw_oids: false)
    assert html =~ "SYNTH-IF-MIB::linkDown"
    assert html =~ "ifOperStatus"
    assert html =~ "down (2)"
    assert html =~ "[REDACTED]"
    assert html =~ "/devices/dev-synth-01"
    assert html =~ "/diagnostics/mibs?oid=1.3.6.1.6.3.1.1.5.3&amp;device_uid=dev-synth-01"
    refute html =~ "INTEGER: 2"

    override_html =
      render_component(&SnmpTrapPanel.panel/1,
        log: %{},
        trap_view: %{trap_view | device_uid: nil},
        device_uid: "dev-override-02",
        show_raw_oids: false
      )

    assert override_html =~ "/diagnostics/mibs?oid=1.3.6.1.6.3.1.1.5.3&amp;device_uid=dev-override-02"

    raw_html = render_component(&SnmpTrapPanel.panel/1, log: %{}, trap_view: trap_view, show_raw_oids: true)
    assert raw_html =~ "1.3.6.1.2.1.2.2.1.8.7"
    assert raw_html =~ "INTEGER: 2"
  end
end
