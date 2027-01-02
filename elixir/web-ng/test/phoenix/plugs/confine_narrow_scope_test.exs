defmodule ServiceRadarWebNGWeb.Plugs.ConfineNarrowScopeTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 3]
  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Auth.NarrowScopes
  alias ServiceRadarWebNGWeb.Plugs.ConfineNarrowScope
  alias ServiceRadarWebNGWeb.Plugs.RequireConfigurationScope
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  describe "narrow-only tokens" do
    test "a plugin.publish token reaches the plugin publish routes" do
      for {method, path} <- [
            {"POST", "/api/admin/plugin-packages"},
            {"POST", "/api/admin/plugin-packages/#{Ecto.UUID.generate()}/upload-url"},
            {"GET", "/api/admin/plugin-packages/#{Ecto.UUID.generate()}"}
          ] do
        conn = run(method, path, "plugin.publish")

        refute conn.halted, "expected #{method} #{path} to pass for plugin.publish"
      end
    end

    test "a dashboard.publish token cannot stage a plugin package" do
      # The gap this plug closes: staging checks `plugins.stage` on the user and
      # never looked at what the token was granted for.
      conn = run("POST", "/api/admin/plugin-packages", "dashboard.publish")

      assert conn.halted
      assert conn.status == 403
      assert %{"error" => "insufficient_scope", "granted" => ["dashboard.publish"]} = decode(conn)
    end

    test "a plugin.publish token cannot publish a dashboard" do
      conn = run("POST", "/api/v1/dashboard-packages", "plugin.publish")

      assert conn.halted
      assert conn.status == 403
    end

    test "ncm narrow scopes enforce read, operate, and restore boundaries" do
      id = Ecto.UUID.generate()

      read_routes = [
        {"GET", "/api/v1/ncm/profiles"},
        {"GET", "/api/v1/ncm/revisions"},
        {"GET", "/api/v1/ncm/revisions/#{id}"},
        {"GET", "/api/v1/ncm/captures"},
        {"GET", "/api/v1/ncm/stanzas"},
        {"GET", "/api/v1/ncm/diff"},
        {"GET", "/api/v1/ncm/search"},
        {"POST", "/api/v1/ncm/search"},
        {"GET", "/api/v1/ncm/scripts"},
        {"GET", "/api/v1/ncm/diagnostics"},
        {"GET", "/api/v1/ncm/executions"},
        {"GET", "/api/v1/ncm/executions/#{id}"},
        {"GET", "/api/v1/ncm/compliance/packs"},
        {"GET", "/api/v1/ncm/compliance/results"}
      ]

      operate_routes = [
        {"POST", "/api/v1/ncm/capture"},
        {"POST", "/api/v1/ncm/profiles"},
        {"PATCH", "/api/v1/ncm/profiles/#{id}"},
        {"POST", "/api/v1/ncm/scripts"},
        {"POST", "/api/v1/ncm/diagnostics"},
        {"POST", "/api/v1/ncm/executions"},
        {"GET", "/api/v1/ncm/executions/#{id}"},
        {"POST", "/api/v1/ncm/executions/#{id}/pause"},
        {"POST", "/api/v1/ncm/executions/#{id}/resume"},
        {"POST", "/api/v1/ncm/executions/#{id}/cancel"}
      ]

      restore_routes = [
        {"POST", "/api/v1/ncm/executions/#{id}/approve"},
        {"POST", "/api/v1/ncm/restore"},
        {"POST", "/api/v1/ncm/compliance/packs"}
      ]

      for {method, path} <- read_routes do
        refute run(method, path, "ncm.read").halted,
               "expected #{method} #{path} allowed for ncm.read"

        assert run(method, path, "ncm.restore").status == 403,
               "expected #{method} #{path} denied for ncm.restore"

        assert run(method, path, "plugin.publish").status == 403,
               "expected #{method} #{path} denied for plugin.publish"
      end

      for {method, path} <- operate_routes do
        refute run(method, path, "ncm.operate").halted,
               "expected #{method} #{path} allowed for ncm.operate"

        assert run(method, path, "ncm.restore").status == 403,
               "expected #{method} #{path} denied for ncm.restore"

        if {method, path} not in read_routes do
          assert run(method, path, "ncm.read").status == 403,
                 "expected #{method} #{path} denied for ncm.read"
        end
      end

      for {method, path} <- read_routes, {method, path} not in operate_routes do
        assert run(method, path, "ncm.operate").status == 403,
               "expected #{method} #{path} denied for ncm.operate"
      end

      for {method, path} <- restore_routes do
        refute run(method, path, "ncm.restore").halted,
               "expected #{method} #{path} allowed for ncm.restore"

        assert run(method, path, "ncm.read").status == 403,
               "expected #{method} #{path} denied for ncm.read"

        assert run(method, path, "ncm.operate").status == 403,
               "expected #{method} #{path} denied for ncm.operate"
      end

      assert run("GET", "/api/v1/ncm/executions/not-a-uuid", "ncm.read").status == 403
      assert run("PATCH", "/api/v1/ncm/profiles/not-a-uuid", "ncm.operate").status == 403
      assert run("POST", "/api/v1/ncm/executions/not-a-uuid/approve", "ncm.restore").status == 403
    end

    test "a plugins.manage token reaches assignment, credential, and controller routes" do
      id = Ecto.UUID.generate()

      for {method, path} <- [
            {"GET", "/api/admin/plugin-assignments"},
            {"POST", "/api/admin/plugin-assignments"},
            {"GET", "/api/admin/plugin-assignments/#{id}"},
            {"PATCH", "/api/admin/plugin-assignments/#{id}"},
            {"GET", "/api/admin/network-credential-rules"},
            {"POST", "/api/admin/network-credential-rules"},
            {"GET", "/api/admin/network-credential-secrets"},
            {"POST", "/api/admin/network-credential-secrets/#{id}/rotate"},
            {"POST", "/api/admin/network-credential-rules/#{id}/enable"},
            {"GET", "/api/admin/ansible-controllers"},
            {"POST", "/api/admin/ansible-controllers/#{id}/disable"},
            {"GET", "/api/admin/plugin-packages"},
            {"GET", "/api/admin/plugins"}
          ] do
        conn = run(method, path, "plugins.manage")

        refute conn.halted, "expected #{method} #{path} to pass for plugins.manage"
      end
    end

    test "a plugins.manage token cannot stage a plugin package" do
      conn = run("POST", "/api/admin/plugin-packages", "plugins.manage")

      assert conn.halted
      assert conn.status == 403
    end

    test "a plugin.publish token cannot create a credential rule" do
      conn = run("POST", "/api/admin/network-credential-rules", "plugin.publish")

      assert conn.halted
      assert conn.status == 403
    end

    test "snmp.read can retrieve readings without starting a walk or changing the device" do
      path = "/api/devices/sr:example/snmp"
      refute run("GET", path, "snmp.read").halted
      refute run("GET", "/api/devices/sr%3Aexample/snmp", "snmp.read").halted
      assert run("POST", path, "snmp.read").status == 403
      assert run("GET", path <> "/credentials", "snmp.read").status == 403
      assert run("GET", path, "snmp.walk").status == 403
      assert run("POST", "/api/v1/snmp/walk", "snmp.read").status == 403
    end

    test "an snmp.walk token reaches only the SNMP walk API endpoints" do
      id = Ecto.UUID.generate()

      refute run("POST", "/api/v1/snmp/walk", "snmp.walk").halted
      refute run("GET", "/api/v1/snmp/walk/#{id}", "snmp.walk").halted

      denied_non_uuid = run("GET", "/api/v1/snmp/walk/not-a-uuid", "snmp.walk")
      assert denied_non_uuid.halted
      assert denied_non_uuid.status == 403

      denied_other_route = run("GET", "/api/v1/snmp/mibs/status", "snmp.walk")
      assert denied_other_route.halted
      assert denied_other_route.status == 403

      denied_other_scope = run("POST", "/api/v1/snmp/walk", "plugin.publish")
      assert denied_other_scope.halted
      assert denied_other_scope.status == 403
    end

    test "sysmon.manage is limited to profile operations and the preview" do
      id = Ecto.UUID.generate()
      path = "/api/admin/sysmon-profiles"

      for {method, suffix} <- [
            {"GET", ""},
            {"POST", ""},
            {"POST", "/preview"},
            {"GET", "/#{id}"},
            {"PATCH", "/#{id}"},
            {"DELETE", "/#{id}"}
          ] do
        refute run(method, path <> suffix, "sysmon.manage").halted
        assert run(method, path <> suffix, "gnmi.manage").halted
      end

      for {method, route} <- [
            {"POST", "/api/query"},
            {"GET", "/api/admin/gnmi-profiles"},
            {"DELETE", path},
            {"PATCH", path <> "/preview"},
            {"GET", path <> "/bad"},
            {"GET", path <> "/#{id}/extra"}
          ] do
        assert run(method, route, "sysmon.manage").halted
      end

      assert "sysmon.manage" in NarrowScopes.cli()
    end

    test "a gnmi.probe token reaches only POST /api/v1/gnmi/capabilities/probe" do
      refute run("POST", "/api/v1/gnmi/capabilities/probe", "gnmi.probe").halted

      for {method, path} <- [
            {"GET", "/api/admin/gnmi-profiles"},
            {"POST", "/api/admin/gnmi-profiles"},
            {"GET", "/api/admin/gnmi-assignments"},
            {"POST", "/api/v1/snmp/walk"},
            {"GET", "/api/v1/gnmi/capabilities/probe"}
          ] do
        conn = run(method, path, "gnmi.probe")
        assert conn.halted, "expected #{method} #{path} to be refused for gnmi.probe"
        assert conn.status == 403
      end
    end

    test "devices.location reaches only /api/v1/devices/:uid/location" do
      for {method, path} <- [
            {"GET", "/api/v1/devices/sr:router-1/location"},
            {"PATCH", "/api/v1/devices/sr:router-1/location"},
            {"DELETE", "/api/v1/devices/sr:router-1/location"},
            {"GET", "/api/v1/devices/sr%3Arouter-1/location"}
          ] do
        refute run(method, path, "devices.location").halted,
               "expected #{method} #{path} to pass for devices.location"

        assert run(method, path, "topology.read").status == 403
      end

      assert run("POST", "/api/v1/devices/sr:router-1/location", "devices.location").status == 403
      assert run("GET", "/api/v1/devices/sr:router-1/visibility", "devices.location").status == 403
      assert run("GET", "/api/v1/topology/replay", "devices.location").status == 403
    end

    test "topology.read reaches only GET /api/v1/topology/replay" do
      refute run("GET", "/api/v1/topology/replay", "topology.read").halted
      assert run("POST", "/api/v1/topology/replay", "topology.read").status == 403
      assert run("GET", "/api/v1/devices/sr:router-1/location", "topology.read").status == 403
      assert run("GET", "/api/v1/topology/replay", "plugin.publish").status == 403
    end

    test "a gnmi.manage token reaches gNMI profile, assignment, device collection, probe, and credential routes" do
      id = Ecto.UUID.generate()
      uid = "sr%3Asynth-core-01"

      for {method, path} <- [
            {"GET", "/api/admin/gnmi-profiles"},
            {"POST", "/api/admin/gnmi-profiles"},
            {"GET", "/api/admin/gnmi-profiles/#{id}"},
            {"PATCH", "/api/admin/gnmi-profiles/#{id}"},
            {"DELETE", "/api/admin/gnmi-profiles/#{id}"},
            {"POST", "/api/admin/gnmi-profiles/sync"},
            {"POST", "/api/admin/gnmi-profiles/preview"},
            {"GET", "/api/admin/gnmi-assignments"},
            {"GET", "/api/admin/gnmi-assignments/#{id}"},
            {"GET", "/api/devices/#{uid}/gnmi/collection"},
            {"PUT", "/api/devices/#{uid}/gnmi/collection"},
            {"DELETE", "/api/devices/#{uid}/gnmi/collection"},
            {"PUT", "/api/devices/#{uid}/interfaces/gnmi%3AEthernet1%2F1/gnmi"},
            {"PUT", "/api/devices/switch-core-01/interfaces/ethernet-1%2F1/gnmi"},
            {"POST", "/api/devices/#{uid}/interfaces/gnmi/bulk"},
            {"POST", "/api/v1/gnmi/capabilities/probe"},
            {"GET", "/api/admin/network-credential-rules"},
            {"GET", "/api/admin/network-credential-secrets"}
          ] do
        conn = run(method, path, "gnmi.manage")
        refute conn.halted, "expected #{method} #{path} to pass for gnmi.manage"
      end

      for {method, path} <- [
            {"GET", "/api/admin/devices"},
            {"POST", "/api/admin/plugin-packages"},
            {"DELETE", "/api/admin/gnmi-assignments/#{id}"},
            {"POST", "/api/devices/#{uid}/gnmi/collection"},
            {"DELETE", "/api/devices/#{uid}/interfaces/gnmi%3AEthernet1%2F1/gnmi"},
            {"GET", "/api/devices/#{uid}/interfaces/gnmi/bulk"}
          ] do
        conn = run(method, path, "gnmi.manage")
        assert conn.halted, "expected #{method} #{path} to be refused for gnmi.manage"
        assert conn.status == 403
      end

      for scope <- ["gnmi.probe", "snmp.read", "dashboard.publish", "mobile"],
          {method, path} <- [
            {"GET", "/api/devices/#{uid}/gnmi/collection"},
            {"PUT", "/api/devices/#{uid}/gnmi/collection"},
            {"DELETE", "/api/devices/#{uid}/gnmi/collection"},
            {"PUT", "/api/devices/#{uid}/interfaces/gnmi%3AEthernet1%2F1/gnmi"},
            {"POST", "/api/devices/#{uid}/interfaces/gnmi/bulk"}
          ] do
        conn = run(method, path, scope)
        assert conn.halted, "expected #{method} #{path} to be refused for #{scope}"
        assert conn.status == 403
      end
    end

    test "a mobile token can read device classification but cannot override it" do
      uid = "dev-synthetic-01"

      allowed = run("GET", "/api/devices/#{uid}/classification", "mobile")
      refute allowed.halted

      denied_write = run("PUT", "/api/devices/#{uid}/classification", "mobile")
      assert denied_write.halted
      assert denied_write.status == 403

      denied_other = run("GET", "/api/devices/#{uid}/classification", "plugin.publish")
      assert denied_other.halted
      assert denied_other.status == 403
    end

    test "a visibility.read token reaches only the read-only passive visibility routes" do
      uid = "sr%3Asynth-host-01"

      for path <- [
            "/api/v1/visibility/summary",
            "/api/v1/visibility/protocols",
            "/api/v1/visibility/classification",
            "/api/v1/visibility/fingerprints",
            "/api/v1/visibility/sensors",
            "/api/v1/visibility/changes",
            "/api/v1/devices/#{uid}/visibility"
          ] do
        refute run("GET", path, "visibility.read").halted,
               "expected GET #{path} to pass for visibility.read"

        assert run("POST", path, "visibility.read").status == 403
        assert run("DELETE", path, "visibility.read").status == 403

        for other_scope <- ["mobile", "plugin.publish", "dashboard.publish", "edge.manage", "gnmi.manage", "snmp.read"] do
          conn = run("GET", path, other_scope)
          assert conn.halted, "expected #{other_scope} to be refused GET #{path}"
          assert conn.status == 403
        end
      end

      assert run("GET", "/api/devices", "visibility.read").status == 403
      assert run("GET", "/api/v1/settings/runtime-features", "visibility.read").status == 403
      assert "visibility.read" in NarrowScopes.cli()
    end

    test "an optical.read token reaches only the read-only optical and hardware health routes" do
      uid = "sr%3Asynth-leaf-01"

      for path <- [
            "/api/v1/transceivers",
            "/api/v1/optical-health",
            "/api/v1/devices/#{uid}/optical-health",
            "/api/v1/devices/#{uid}/hardware-health",
            "/api/v1/devices/#{uid}/sensors",
            "/api/v1/devices/#{uid}/hardware-entities",
            "/api/v1/devices/#{uid}/hardware-resources",
            "/api/v1/devices/#{uid}/availability-heatmap"
          ] do
        refute run("GET", path, "optical.read").halted,
               "expected GET #{path} to pass for optical.read"

        assert run("POST", path, "optical.read").status == 403
        assert run("DELETE", path, "optical.read").status == 403

        for other_scope <- ["mobile", "plugin.publish", "dashboard.publish", "visibility.read", "snmp.read"] do
          conn = run("GET", path, other_scope)
          assert conn.halted, "expected #{other_scope} to be refused GET #{path}"
          assert conn.status == 403
        end
      end

      assert run("GET", "/api/devices", "optical.read").status == 403
      assert run("GET", "/api/v1/settings/runtime-features", "optical.read").status == 403
      assert "optical.read" in NarrowScopes.cli()
    end

    test "accounting.read and accounting.manage enforce exact read/write boundaries and PDF any-format pipeline" do
      id = Ecto.UUID.generate()
      port_id = Ecto.UUID.generate()
      uid = "ups-1.example.net"

      read_paths = [
        "/api/v1/billing/accounts",
        "/api/v1/billing/accounts/#{id}",
        "/api/v1/billing/accounts/#{id}/periods",
        "/api/v1/billing/periods/#{id}/statement.pdf",
        "/api/v1/accounting/backbone-groups",
        "/api/v1/accounting/backbone-groups/#{id}/series",
        "/api/v1/accounting/interfaces/eth0/dual-axis",
        "/api/v1/devices/#{uid}/power",
        "/api/v1/power/topology",
        "/api/v1/power/topology/edges",
        "/api/v1/power/accounts",
        "/api/v1/power/billing-accounts",
        "/api/v1/power/billing-accounts/#{id}/periods",
        "/api/v1/power/billing-periods/#{id}/statement.pdf"
      ]

      for path <- read_paths do
        refute run("GET", path, "accounting.read").halted,
               "expected GET #{path} to pass for accounting.read"

        refute run("GET", path, "accounting.manage").halted,
               "expected GET #{path} to pass for accounting.manage"

        assert run("GET", path, "visibility.read").status == 403
        assert run("GET", path, "mobile").status == 403

        assert %{route: route, pipe_through: pipe_through} =
                 Phoenix.Router.route_info(Router, "GET", path, "host01.example.com")

        refute route =~ "*"

        if String.ends_with?(path, "/statement.pdf") do
          assert pipe_through == [:api_auth_any_format, :rate_limit_api_user]
        else
          assert pipe_through == [:api_key_auth, :rate_limit_api_user]
        end
      end

      mutation_requests = [
        {"POST", "/api/v1/billing/accounts"},
        {"PATCH", "/api/v1/billing/accounts/#{id}"},
        {"DELETE", "/api/v1/billing/accounts/#{id}"},
        {"POST", "/api/v1/billing/accounts/#{id}/ports"},
        {"DELETE", "/api/v1/billing/accounts/#{id}/ports/#{port_id}"},
        {"POST", "/api/v1/billing/accounts/#{id}/periods/finalize"},
        {"POST", "/api/v1/billing/periods/#{id}/send"},
        {"POST", "/api/v1/accounting/backbone-groups"},
        {"POST", "/api/v1/accounting/billing-periods/#{id}/email-statement"},
        {"POST", "/api/v1/power/topology/edges"},
        {"PATCH", "/api/v1/power/topology/edges/#{id}"},
        {"DELETE", "/api/v1/power/topology/edges/#{id}"},
        {"POST", "/api/v1/power/accounts"},
        {"PATCH", "/api/v1/power/accounts/#{id}"},
        {"POST", "/api/v1/power/billing-accounts"},
        {"PATCH", "/api/v1/power/billing-accounts/#{id}"},
        {"POST", "/api/v1/power/billing-accounts/#{id}/periods/finalize"},
        {"POST", "/api/v1/power/billing-periods/#{id}/send"}
      ]

      for {method, path} <- mutation_requests do
        assert %{route: route, pipe_through: pipe_through} =
                 Phoenix.Router.route_info(Router, method, path, "host01.example.com")

        refute route =~ "*"
        assert pipe_through == [:api_key_auth, :rate_limit_api_user]

        assert run(method, path, "accounting.read").status == 403,
               "expected accounting.read to be refused #{method} #{path}"

        refute run(method, path, "accounting.manage").halted,
               "expected accounting.manage to pass #{method} #{path}"

        assert run(method, path, "visibility.read").status == 403
        assert run(method, path, "mobile").status == 403
      end

      # Verify PDF statement routes through the actual :api_auth_any_format RequireConfigurationScope gate
      active_scope = %Scope{user: %{id: Ecto.UUID.generate(), status: :active}}

      for pdf_path <- [
            "/api/v1/billing/periods/#{id}/statement.pdf",
            "/api/v1/power/billing-periods/#{id}/statement.pdf"
          ] do
        for allowed_scope <- ["accounting.read", "accounting.manage", "read"] do
          conn =
            "GET"
            |> build_conn(pdf_path, nil)
            |> assign(:current_scope, active_scope)
            |> assign(:oauth_token_scope, allowed_scope)
            |> RequireConfigurationScope.call(path_prefixes: [["api"], ["topology"]])

          refute conn.halted, "expected #{allowed_scope} to pass any-format gate for #{pdf_path}"
        end

        for denied_scope <- ["visibility.read", "mobile", "dashboard.publish"] do
          conn =
            "GET"
            |> build_conn(pdf_path, nil)
            |> assign(:current_scope, active_scope)
            |> assign(:oauth_token_scope, denied_scope)
            |> RequireConfigurationScope.call(path_prefixes: [["api"], ["topology"]])

          assert conn.halted, "expected #{denied_scope} to be refused on any-format gate for #{pdf_path}"
          assert conn.status == 403
        end
      end

      # Ensure every allowlisted accounting.read and accounting.manage route was exercised above
      all_requests = Enum.map(read_paths, &{"GET", &1}) ++ mutation_requests

      for scope_name <- ["accounting.read", "accounting.manage"],
          {method, matcher} <- NarrowScopes.routes(scope_name) do
        assert Enum.any?(all_requests, fn {verb, path} -> verb == method and path =~ matcher end),
               "missing test request for #{scope_name} #{method} #{inspect(matcher)}"
      end

      assert "accounting.read" in NarrowScopes.cli()
      assert "accounting.manage" in NarrowScopes.cli()
    end

    test "a settings.restore token reaches the four Terraform declarative settings families only" do
      id = Ecto.UUID.generate()

      for {method, path} <- [
            {"GET", "/api/admin/network-credential-secrets"},
            {"POST", "/api/admin/network-credential-secrets"},
            {"GET", "/api/admin/network-credential-secrets/#{id}"},
            {"PATCH", "/api/admin/network-credential-secrets/#{id}"},
            {"DELETE", "/api/admin/network-credential-secrets/#{id}"},
            {"GET", "/api/admin/network-credential-rules"},
            {"POST", "/api/admin/network-credential-rules"},
            {"GET", "/api/admin/network-credential-rules/#{id}"},
            {"PATCH", "/api/admin/network-credential-rules/#{id}"},
            {"DELETE", "/api/admin/network-credential-rules/#{id}"},
            {"POST", "/api/admin/network-credential-rules/#{id}/enable"},
            {"POST", "/api/admin/network-credential-rules/#{id}/disable"},
            {"GET", "/api/admin/ansible-controllers"},
            {"POST", "/api/admin/ansible-controllers"},
            {"GET", "/api/admin/ansible-controllers/#{id}"},
            {"PATCH", "/api/admin/ansible-controllers/#{id}"},
            {"DELETE", "/api/admin/ansible-controllers/#{id}"},
            {"POST", "/api/admin/ansible-controllers/#{id}/enable"},
            {"POST", "/api/admin/ansible-controllers/#{id}/disable"},
            {"GET", "/api/admin/ansible-repositories"},
            {"POST", "/api/admin/ansible-repositories"},
            {"GET", "/api/admin/ansible-repositories/#{id}"},
            {"PATCH", "/api/admin/ansible-repositories/#{id}"},
            {"DELETE", "/api/admin/ansible-repositories/#{id}"}
          ] do
        conn = run(method, path, "settings.restore")

        refute conn.halted, "expected #{method} #{path} to pass for settings.restore"
      end

      for {method, path} <- [
            {"POST", "/api/admin/network-credential-secrets/#{id}/rotate"},
            {"POST", "/api/admin/ansible-operations"},
            {"POST", "/api/admin/plugin-packages"},
            {"GET", "/api/admin/users"},
            {"POST", "/api/v1/dashboard-packages"}
          ] do
        conn = run(method, path, "settings.restore")

        assert conn.halted, "expected #{method} #{path} to be denied for settings.restore"
        assert conn.status == 403
      end
    end

    test "an edge.manage token reaches edge packages, collectors, NATS, edge sites and agents" do
      id = Ecto.UUID.generate()

      for {method, path} <- [
            {"GET", "/api/admin/edge-packages"},
            {"POST", "/api/admin/edge-packages"},
            {"GET", "/api/admin/edge-packages/defaults"},
            {"GET", "/api/admin/edge-packages/#{id}"},
            {"DELETE", "/api/admin/edge-packages/#{id}"},
            {"POST", "/api/admin/edge-packages/#{id}/revoke"},
            {"GET", "/api/admin/collectors"},
            {"POST", "/api/admin/collectors"},
            {"GET", "/api/admin/collectors/grants"},
            {"GET", "/api/admin/collectors/#{id}"},
            {"GET", "/api/admin/collectors/#{id}/instances"},
            {"POST", "/api/admin/collectors/#{id}/revoke"},
            {"POST", "/api/admin/collectors/#{id}/reenroll"},
            {"POST", "/api/admin/collectors/#{id}/instances/#{id}/revoke"},
            {"GET", "/api/admin/nats/account"},
            {"GET", "/api/admin/nats/credentials"},
            {"GET", "/api/admin/managed-components/bootstrap"},
            {"POST", "/api/admin/managed-components"},
            {"GET", "/api/admin/managed-components/#{id}"},
            {"POST", "/api/admin/managed-components/#{id}/rotate"},
            {"GET", "/api/admin/edge-sites"},
            {"POST", "/api/admin/edge-sites"},
            {"GET", "/api/admin/edge-sites/#{id}"},
            {"DELETE", "/api/admin/edge-sites/#{id}"},
            {"POST", "/api/admin/edge-sites/#{id}/bundle"},
            {"POST", "/api/admin/edge-sites/#{id}/nats-leaf-addon"},
            {"GET", "/api/admin/agents"},
            {"GET", "/api/admin/agents/edge-pipeline-readiness"},
            {"POST", "/api/admin/agents/#{id}/retire"},
            {"DELETE", "/api/admin/agents/#{id}"},
            {"GET", "/api/admin/version"}
          ] do
        refute run(method, path, "edge.manage").halted, "expected #{method} #{path} to pass for edge.manage"
      end
    end

    test "an edge.manage token cannot reach plugin, device or gateway-cert routes" do
      for {method, path} <- [
            {"POST", "/api/admin/plugin-packages"},
            {"GET", "/api/admin/devices"},
            {"POST", "/api/admin/gateways/gw-1/agent-certs/agent-1/revoke"},
            {"POST", "/api/admin/plugin-assignments"}
          ] do
        conn = run(method, path, "edge.manage")
        assert conn.halted, "expected #{method} #{path} to be refused for edge.manage"
        assert conn.status == 403
      end

      for {method, path} <- [
            {"POST", "/api/admin/agents/agent-1/retire"},
            {"DELETE", "/api/admin/agents/agent-1"}
          ] do
        conn = run(method, path, "plugin.publish")
        assert conn.halted, "expected #{method} #{path} to be refused for plugin.publish"
        assert conn.status == 403
      end
    end

    test "non-edge narrow scopes cannot reach edge-site health routes" do
      id = Ecto.UUID.generate()

      for scope <- ["plugin.publish", "plugins.manage", "mobile", "visibility.read"],
          {method, path} <- [
            {"GET", "/api/admin/edge-sites"},
            {"GET", "/api/admin/edge-sites/#{id}"},
            {"POST", "/api/admin/edge-sites/#{id}/nats-leaf-addon"}
          ] do
        conn = run(method, path, scope)
        assert conn.halted, "expected #{method} #{path} to be refused for #{scope}"
        assert conn.status == 403
      end

      for method <- ["GET", "DELETE", "PATCH"] do
        conn = run(method, "/api/admin/edge-sites/#{id}/nats-leaf-addon", "edge.manage")
        assert conn.halted, "expected #{method} nats-leaf-addon to be refused for edge.manage"
        assert conn.status == 403
      end
    end

    test "non-edge narrow scopes cannot reach unified collector fleet routes" do
      id = Ecto.UUID.generate()

      for scope <- ["mobile", "dashboard.publish", "plugins.manage"],
          {method, path} <- [
            {"GET", "/api/admin/collectors/grants"},
            {"GET", "/api/admin/collectors/#{id}/instances"},
            {"POST", "/api/admin/collectors/#{id}/reenroll"},
            {"POST", "/api/admin/collectors/#{id}/instances/#{id}/revoke"}
          ] do
        conn = run(method, path, scope)
        assert conn.halted, "expected #{method} #{path} to be refused for #{scope}"
        assert conn.status == 403
      end
    end

    test "managed certificate routes remain confined by method, action, and scope" do
      for {method, path, scope} <- [
            {"DELETE", "/api/admin/managed-components/example-client", "edge.manage"},
            {"POST", "/api/admin/managed-components/example-client/unknown", "edge.manage"},
            {"POST", "/api/admin/nats/certificate-authorization/unknown", "edge.manage"},
            {"POST", "/api/admin/nats/certificate-authorization/bootstrap", "edge.manage"},
            {"POST", "/api/admin/managed-components/adopt", "edge.manage"},
            {"POST", "/api/admin/managed-components/example-client/revoke", "edge.manage"},
            {"POST", "/api/admin/managed-components/example-client/reenroll", "edge.manage"},
            {"GET", "/api/admin/managed-components/bootstrap", "plugin.publish"},
            {"POST", "/api/admin/managed-components/adopt", "plugins.manage"}
          ] do
        conn = run(method, path, scope)
        assert conn.halted
        assert conn.status == 403
      end
    end

    test "a narrow token is refused on unrelated API routes" do
      for {method, path} <- [
            {"GET", "/api/admin/devices"},
            {"POST", "/api/admin/plugin-assignments"},
            {"POST", "/api/admin/plugin-packages/#{Ecto.UUID.generate()}/approve"},
            {"GET", "/api/admin/nats/credentials"}
          ] do
        conn = run(method, path, "plugin.publish")

        assert conn.halted, "expected #{method} #{path} to be refused for plugin.publish"
        assert conn.status == 403
      end
    end

    test "approving a package is not reachable with a publish scope" do
      # Publishing and approving are deliberately different privileges; a CLI
      # token must not be able to approve what it just staged.
      conn = run("POST", "/api/admin/plugin-packages/#{Ecto.UUID.generate()}/approve", "plugin.publish")

      assert conn.halted
      assert conn.status == 403
    end

    test "the path matcher is anchored so a nested segment cannot be reached" do
      conn = run("POST", "/api/admin/plugin-packages/x/upload-url/../approve", "plugin.publish")

      assert conn.halted
    end

    test "a token holding both narrow scopes reaches both surfaces" do
      assert run("POST", "/api/admin/plugin-packages", "dashboard.publish plugin.publish").halted == false
      assert run("POST", "/api/v1/dashboard-packages", "dashboard.publish plugin.publish").halted == false
    end
  end

  describe "callers this plug must not regress" do
    test "a request with no scope assign passes through" do
      # API keys, legacy static keys and browser sessions never set
      # :oauth_token_scope. They stay gated by RBAC in the controller.
      conn =
        "POST"
        |> build_conn("/api/admin/plugin-packages", nil)
        |> ConfineNarrowScope.call([])

      refute conn.halted
    end

    test "coarse client-credential scopes pass through untouched" do
      for scope <- NarrowScopes.coarse() do
        conn = run("POST", "/api/admin/plugin-packages", scope)

        refute conn.halted, "expected coarse scope #{scope} to pass"
      end
    end

    test "a coarse scope alongside a narrow one still passes" do
      refute run("GET", "/api/admin/devices", "read plugin.publish").halted
    end
  end

  describe "NarrowScopes.allowed?/3" do
    test "an empty scope set is allowed" do
      assert NarrowScopes.allowed?([], "POST", "/api/admin/plugin-packages")
    end

    test "an unknown narrow scope is allowed nowhere" do
      refute NarrowScopes.allowed?(["something.else"], "POST", "/api/admin/plugin-packages")
      refute NarrowScopes.allowed?(["something.else"], "GET", "/api/admin/devices")
    end

    test "method is part of the match" do
      assert NarrowScopes.allowed?(["plugin.publish"], "POST", "/api/admin/plugin-packages")
      refute NarrowScopes.allowed?(["plugin.publish"], "DELETE", "/api/admin/plugin-packages")
    end

    test "parse/1 splits a space-separated claim" do
      assert NarrowScopes.parse("a b  c") == ["a", "b", "c"]
      assert NarrowScopes.parse(nil) == []
      assert NarrowScopes.parse("") == []
    end

    test "every known narrow scope declares at least one route" do
      for scope <- NarrowScopes.known() do
        refute NarrowScopes.routes(scope) == [], "#{scope} allowlists nothing, so it grants nothing"
      end
    end

    test "no narrow scope can reach runtime feature settings endpoints" do
      for scope <- NarrowScopes.known(),
          {method, path} <- [
            {"GET", "/api/v1/settings/runtime-features"},
            {"GET", "/api/v1/settings/runtime-features/mcp"},
            {"PATCH", "/api/v1/settings/runtime-features/mcp"},
            {"PATCH", "/api/v1/settings/runtime-features/remote_access"}
          ] do
        conn = run(method, path, scope)

        assert conn.halted, "expected #{scope} to be denied #{method} #{path}"
        assert conn.status == 403
      end
    end
  end

  defp run(method, path, scope) do
    method
    |> build_conn(path, nil)
    |> assign(:oauth_token_scope, scope)
    |> ConfineNarrowScope.call([])
  end

  defp decode(conn), do: Jason.decode!(conn.resp_body)
end
