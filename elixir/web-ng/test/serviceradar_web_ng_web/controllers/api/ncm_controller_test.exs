defmodule ServiceRadarWebNGWeb.Api.NcmControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNGWeb.Api.NcmController
  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec

  @moduletag :db_free

  test "RBAC denies viewer scope from verbatim NCM config reads, diffs, searches, and restores" do
    viewer_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :viewer, email: "viewer@example.net"},
      permissions: MapSet.new(["devices.view"])
    }

    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.configs.view")
    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.diagnostics.run")
    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.scripts.execute")
    assert {:error, :forbidden} = Ncm.authorize(viewer_scope, "ncm.configs.restore")

    conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, viewer_scope)
      |> NcmController.list_revisions(%{})

    assert conn.status == 403
  end

  test "search returns 403 when caller lacks ncm.configs.view" do
    no_perm_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :viewer, email: "viewer@example.net"},
      permissions: MapSet.new()
    }

    conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, no_perm_scope)
      |> NcmController.search(%{"q" => "snmp-server"})

    assert conn.status == 403
  end

  test "create_execution rejects restore and unknown kinds so ncm.operate cannot launch restores" do
    admin_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :admin, email: "admin@example.net"},
      permissions:
        MapSet.new([
          "ncm.configs.view",
          "ncm.diagnostics.run",
          "ncm.scripts.execute",
          "ncm.configs.restore"
        ])
    }

    restore_conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.create_execution(%{"kind" => "restore", "restore_revision_id" => Ecto.UUID.generate()})

    assert restore_conn.status == 422

    unknown_conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.create_execution(%{"kind" => "unknown_op"})

    assert unknown_conn.status == 422

    assert {:error, {:invalid_execution_kind, :restore}} =
             Ncm.launch_execution(admin_scope, %{kind: :restore}, [])

    assert {:error, {:invalid_execution_kind, "restore"}} =
             Ncm.launch_execution(admin_scope, %{"kind" => "restore"}, [])
  end

  test "AdminSpec OpenAPI document publishes /api/v1/ncm operations and required query params" do
    doc = AdminSpec.document()
    paths = doc["paths"]

    assert get_in(paths, ["/api/v1/ncm/revisions", "get"])
    assert get_in(paths, ["/api/v1/ncm/diff", "get"])
    assert get_in(paths, ["/api/v1/ncm/search", "post"])
    assert get_in(paths, ["/api/v1/ncm/executions", "post"])
    assert get_in(paths, ["/api/v1/ncm/restore", "post"])
    assert get_in(doc, ["components", "schemas", "NcmExecutionRequest"])

    stanza_params = get_in(paths, ["/api/v1/ncm/stanzas", "get", "parameters"])
    assert Enum.any?(stanza_params, &(&1["name"] == "revision_id" and &1["required"] == true))

    diff_params = get_in(paths, ["/api/v1/ncm/diff", "get", "parameters"])
    assert Enum.any?(diff_params, &(&1["name"] == "from" and &1["required"] == true))
    assert Enum.any?(diff_params, &(&1["name"] == "to" and &1["required"] == true))
    assert Enum.any?(diff_params, &(&1["name"] == "stanza_kind" and &1["required"] == false))
  end

  test "launch_execution requires explicit target_query when devices list is empty" do
    admin_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :admin, email: "admin@example.net"},
      permissions:
        MapSet.new([
          "ncm.configs.view",
          "ncm.diagnostics.run",
          "ncm.scripts.execute",
          "ncm.configs.restore"
        ])
    }

    assert {:error, :target_query_required} =
             Ncm.launch_execution(admin_scope, %{kind: :backup}, [])

    assert {:error, :conflicting_target_selection} =
             Ncm.launch_execution(
               admin_scope,
               %{kind: :backup, target_query: "in:devices uid:sr:other"},
               [%{device_uid: "sr:edge-1"}]
             )
  end

  test "scope_actor preserves effective permissions and role_profile_id when scope.permissions is nil" do
    profile_id = Ecto.UUID.generate()

    scope =
      Scope.for_user(%{
        id: Ecto.UUID.generate(),
        role: :operator,
        role_profile_id: profile_id,
        email: "op@example.net"
      })

    actor = Ncm.scope_actor(scope)
    assert actor.role_profile_id == profile_id
    assert %MapSet{} = actor.permissions
    assert MapSet.member?(actor.permissions, "ncm.configs.view")
  end

  test "malformed API payloads return 422 instead of raising" do
    admin_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :admin, email: "admin@example.net"},
      permissions:
        MapSet.new([
          "ncm.configs.view",
          "ncm.diagnostics.run",
          "ncm.scripts.execute",
          "ncm.configs.restore"
        ])
    }

    for bad_exec <- [
          %{"kind" => "backup", "devices" => "not-a-list"},
          %{"kind" => "backup", "devices" => ["not-an-object"]},
          %{"kind" => "script", "variables" => ["not-a-map"]},
          %{"kind" => "backup", "target_query" => 123},
          %{"kind" => "backup", "vendor_syntax" => 123},
          %{"kind" => "script", "script_id" => "not-a-uuid"},
          %{"kind" => "backup", "approval_required" => "yes"},
          %{"kind" => "script", "rollback_on_failure" => "yes"},
          %{"kind" => "backup", "config_kind" => "bogus"},
          %{"kind" => "script", "config_kind" => "startup"},
          %{"kind" => "diagnostic", "config_kind" => "running"},
          %{"kind" => "diagnostic", "approval_required" => true},
          %{"kind" => "backup", "rollback_on_failure" => true}
        ] do
      conn =
        build_conn()
        |> Plug.Conn.assign(:current_scope, admin_scope)
        |> NcmController.create_execution(bad_exec)

      assert conn.status == 422, "expected 422 for #{inspect(bad_exec)}, got #{conn.status}"
    end

    bad_search =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.search(%{"q" => 123})

    assert bad_search.status == 422

    bad_capture =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.capture(%{"device_uid" => 42})

    assert bad_capture.status == 422

    bad_restore =
      build_conn()
      |> Plug.Conn.assign(:current_scope, admin_scope)
      |> NcmController.restore(%{"revision_id" => "not-a-uuid", "device_uid" => 42})

    assert bad_restore.status == 422
  end

  test "DiffComponents side-by-side mode aligns paired replacements and renders inline word highlights" do
    alias ServiceRadarWebNGWeb.NcmLive.DiffComponents

    require Phoenix.LiveViewTest

    diff_result = %{
      "lines_added" => 1,
      "lines_removed" => 1,
      "unified_patch" => "@@ -1,2 +1,2 @@\n-hostname edge01\n+hostname core01\n interface Eth1\n",
      "hunks" => [
        %{
          "old_start" => 1,
          "old_count" => 2,
          "new_start" => 1,
          "new_count" => 2,
          "lines" => [
            %{
              "kind" => "removed",
              "old_line" => 1,
              "new_line" => nil,
              "text" => "hostname edge01",
              "word_spans" => [
                %{"kind" => "equal", "text" => "hostname "},
                %{"kind" => "removed", "text" => "edge01"}
              ]
            },
            %{
              "kind" => "added",
              "old_line" => nil,
              "new_line" => 1,
              "text" => "hostname core01",
              "word_spans" => [
                %{"kind" => "equal", "text" => "hostname "},
                %{"kind" => "added", "text" => "core01"}
              ]
            },
            %{
              "kind" => "context",
              "old_line" => 2,
              "new_line" => 2,
              "text" => "interface Eth1",
              "word_spans" => []
            }
          ]
        }
      ]
    }

    rows = DiffComponents.side_by_side_rows(hd(diff_result["hunks"])["lines"])
    assert [{%{"kind" => "removed"}, %{"kind" => "added"}}, {%{"kind" => "context"}, %{"kind" => "context"}}] = rows

    html =
      Phoenix.LiveViewTest.render_component(&DiffComponents.compare_panel/1,
        diff_form: Phoenix.Component.to_form(%{}, as: :diff),
        revisions: [],
        diff_result: diff_result,
        diff_mode: "side_by_side"
      )

    assert html =~ "bg-red-500/25 font-semibold"
    assert html =~ "bg-emerald-500/25 font-semibold"
    assert html =~ "edge01"
    assert html =~ "core01"
  end

  test "NCM LiveView components render unbounded collections via LiveView stream containers" do
    alias ServiceRadarWebNGWeb.NcmLive.BackupsComponents
    alias ServiceRadarWebNGWeb.NcmLive.ComplianceComponents
    alias ServiceRadarWebNGWeb.NcmLive.ExecutionsComponents
    alias ServiceRadarWebNGWeb.NcmLive.ScriptsComponents

    require Phoenix.LiveViewTest

    stanza = %{
      id: "st-1",
      stanza_kind: "address_family",
      stanza_key: "ipv4 unicast",
      parent_stanza_key: "router_bgp:64496",
      yang_path: nil,
      config_format: "cli_text",
      line_start: 2,
      line_end: 4,
      body: "address-family ipv4 unicast"
    }

    backups_html =
      Phoenix.LiveViewTest.render_component(&BackupsComponents.backups_panel/1,
        revisions: [],
        selected_revision: %{id: "rev-1"},
        stanzas: [{"stanzas-st-1", stanza}],
        can_restore: false
      )

    assert backups_html =~ ~s(id="ncm-stanzas")
    assert backups_html =~ ~s(phx-update="stream")
    assert backups_html =~ ~s(id="stanzas-st-1")

    yang_stanza = %{
      id: "st-2",
      stanza_kind: "interface",
      stanza_key: "Ethernet1",
      parent_stanza_key: "openconfig-interfaces",
      yang_path: "/interfaces/interface[name=Ethernet1]",
      config_format: "yang_json_ietf",
      line_start: 1,
      line_end: 1,
      body: ~s({"name":"Ethernet1","config":{"mtu":9216}})
    }

    yang_html =
      Phoenix.LiveViewTest.render_component(&BackupsComponents.backups_panel/1,
        revisions: [
          %{
            id: "rev-y1",
            device_uid: "sr:leaf-01",
            transport_used: "gnmi",
            config_format: "yang_json_ietf",
            config_kind: :running,
            vendor_syntax: "arista_eos",
            stanza_count: 1,
            content_hash: "abcdef0123456789"
          }
        ],
        selected_revision: %{
          id: "rev-y1",
          yang_models: [
            %{"name" => "openconfig-interfaces", "organization" => "OpenConfig", "version" => "3.0.0"}
          ]
        },
        stanzas: [{"stanzas-st-2", yang_stanza}],
        device_uid: "sr:leaf-01",
        can_run_diag: true,
        can_restore: false
      )

    assert yang_html =~ "gNMI / YANG"
    assert yang_html =~ "ncm-gnmi-capabilities-panel"
    assert yang_html =~ "openconfig-interfaces"
    assert yang_html =~ "/interfaces/interface[name=Ethernet1]"
    assert yang_html =~ "YANG JSON Subtree"

    target = %{
      id: "tgt-1",
      device_uid: "sr:edge-1",
      host: "192.0.2.1",
      is_canary: true,
      state: :completed,
      attempt_count: 1,
      return_id: "ncm-ret-1",
      last_error: nil,
      output_body: "ok"
    }

    exec_html =
      Phoenix.LiveViewTest.render_component(&ExecutionsComponents.executions_panel/1,
        executions: [],
        selected_execution: %{id: "exec-1", kind: :script, state: :running},
        selected_execution_targets: [{"selected_execution_targets-tgt-1", target}],
        can_run_diag: true,
        can_exec_script: true,
        can_restore: false
      )

    assert exec_html =~ ~s(id="ncm-execution-targets")
    assert exec_html =~ ~s(phx-update="stream")
    assert exec_html =~ ~s(id="selected_execution_targets-tgt-1")

    script = %{
      id: "scr-1",
      name: "ntp-sync",
      execution_kind: "cli_chasm",
      cli_template: "ntp server 192.0.2.123",
      gnmi_operations: []
    }

    scripts_html =
      Phoenix.LiveViewTest.render_component(&ScriptsComponents.scripts_panel/1,
        scripts: [{"scripts-scr-1", script}],
        script_options: [{"ntp-sync", "scr-1"}],
        vendor_options: [{"cisco_ios", "cisco_ios"}],
        can_exec_script: true,
        script_form: Phoenix.Component.to_form(%{}, as: :script),
        launch_script_form: Phoenix.Component.to_form(%{}, as: :launch_script)
      )

    assert scripts_html =~ ~s(id="ncm-scripts-list")
    assert scripts_html =~ ~s(phx-update="stream")
    assert scripts_html =~ ~s(id="scripts-scr-1")
    assert scripts_html =~ ~s(id="ncm-launch-script-form")

    diag = %{id: "diag-1", name: "bgp-summary", cli_template: "show bgp summary"}

    diags_html =
      Phoenix.LiveViewTest.render_component(&ScriptsComponents.diagnostics_panel/1,
        diagnostics: [{"diagnostics-diag-1", diag}],
        diagnostic_options: [{"bgp-summary", "diag-1"}],
        vendor_options: [{"cisco_ios", "cisco_ios"}],
        can_run_diag: true,
        diagnostic_form: Phoenix.Component.to_form(%{}, as: :diagnostic),
        launch_diagnostic_form: Phoenix.Component.to_form(%{}, as: :launch_diagnostic)
      )

    assert diags_html =~ ~s(id="ncm-diagnostics-list")
    assert diags_html =~ ~s(phx-update="stream")
    assert diags_html =~ ~s(id="diagnostics-diag-1")
    assert diags_html =~ ~s(id="ncm-launch-diagnostic-form")

    # LiveView rejects a stream patch if even the empty-state child has no ID.
    for html <- [yang_html, scripts_html, diags_html] do
      document = LazyHTML.from_fragment(html)
      assert document |> LazyHTML.query(~s|[phx-update="stream"] > :not([id])|) |> Enum.empty?()
    end

    pack = %{id: "pack-1", name: "baseline", description: "Baseline hardening"}

    compliance_html =
      Phoenix.LiveViewTest.render_component(&ComplianceComponents.compliance_panel/1,
        compliance_packs: [{"compliance_packs-pack-1", pack}],
        compliance_results: []
      )

    assert compliance_html =~ ~s(id="ncm-compliance-packs")
    assert compliance_html =~ ~s(phx-update="stream")
    assert compliance_html =~ ~s(id="compliance_packs-pack-1")
  end

  test "NarrowScopes, RBAC, and OpenAPI gate device credential rule, test-access, and override routes" do
    alias ServiceRadar.Credentials.NetworkCredentialRule
    alias ServiceRadar.Credentials.NetworkCredentialSecret
    alias ServiceRadarWebNGWeb.Api.NcmCredentialController
    alias ServiceRadarWebNGWeb.Auth.NarrowScopes
    alias ServiceRadarWebNGWeb.NcmLive.CredentialComponents
    alias ServiceRadarWebNGWeb.NcmLive.Index, as: NcmIndexLive

    require Phoenix.LiveViewTest

    eff_path = "/api/v1/ncm/devices/sr:edge-01/effective-credential"
    test_path = "/api/v1/ncm/devices/sr:edge-01/test-access"
    override_path = "/api/v1/ncm/devices/sr:edge-01/credential-override"

    assert NarrowScopes.allowed?(["ncm.read"], "GET", eff_path)
    refute NarrowScopes.allowed?(["ncm.read"], "POST", test_path)
    refute NarrowScopes.allowed?(["ncm.read"], "POST", override_path)

    assert NarrowScopes.allowed?(["ncm.operate"], "POST", test_path)
    refute NarrowScopes.allowed?(["ncm.operate"], "POST", override_path)

    assert NarrowScopes.allowed?(["ncm.restore"], "POST", override_path)
    refute NarrowScopes.allowed?(["optical.read"], "GET", eff_path)

    doc = AdminSpec.document()
    assert get_in(doc, ["paths", "/api/v1/ncm/devices/{device_uid}/effective-credential", "get"])
    assert get_in(doc, ["paths", "/api/v1/ncm/devices/{device_uid}/test-access", "post"])
    assert get_in(doc, ["paths", "/api/v1/ncm/devices/{device_uid}/credential-override", "post"])
    override_schema = get_in(doc, ["components", "schemas", "NcmCredentialOverrideRequest"])
    assert override_schema
    refute Map.has_key?(override_schema["properties"], "secret_id")

    # Shared kind normalizer rejects restore and unknown kinds cleanly.
    assert {:ok, :script} = Ncm.normalize_generic_kind("script")
    assert {:ok, :diagnostic} = Ncm.normalize_generic_kind(:diagnostic)
    assert {:ok, :backup} = Ncm.normalize_generic_kind("backup")
    assert {:error, {:invalid_execution_kind, "restore"}} = Ncm.normalize_generic_kind("restore")

    viewer_scope = %Scope{
      user: %{id: Ash.UUIDv7.generate(), role: :viewer, email: "viewer@example.net"},
      permissions: MapSet.new(["devices.view"])
    }

    assert 403 ==
             build_conn()
             |> Plug.Conn.assign(:current_scope, viewer_scope)
             |> NcmCredentialController.effective_credential(%{"device_uid" => "sr:edge-01"})
             |> Map.fetch!(:status)

    assert 403 ==
             build_conn()
             |> Plug.Conn.assign(:current_scope, viewer_scope)
             |> NcmCredentialController.test_access(%{"device_uid" => "sr:edge-01"})
             |> Map.fetch!(:status)

    operator_scope = %Scope{
      user: %{id: Ash.UUIDv7.generate(), role: :operator, email: "op@example.net"},
      permissions: MapSet.new(["ncm.configs.view", "ncm.diagnostics.run"])
    }

    manager_scope = %Scope{
      user: %{id: Ash.UUIDv7.generate(), role: :admin, email: "admin@example.net"},
      permissions: MapSet.new(["ncm.configs.view", "ncm.diagnostics.run", "settings.credentials.manage"])
    }

    assert 403 ==
             build_conn()
             |> Plug.Conn.assign(:current_scope, operator_scope)
             |> NcmCredentialController.create_override(%{"device_uid" => "sr:edge-01"})
             |> Map.fetch!(:status)

    # Override API rejects undocumented private_key_pem alias and does not bypass secret creation via secret_id.
    assert {:error, _} =
             Ncm.create_device_credential_override(manager_scope, "sr:edge-01", %{
               "auth_method" => "ssh_private_key",
               "username" => "netops",
               "private_key_pem" => Ash.UUIDv7.generate()
             })

    assert {:error, _} =
             Ncm.create_device_credential_override(manager_scope, "sr:edge-01", %{
               "auth_method" => "username_password",
               "secret_id" => Ash.UUIDv7.generate()
             })

    # Effective-credential summary hides targeting/trust config and gates enable-password status on settings.credentials.manage.
    sample_rule = %NetworkCredentialRule{
      id: Ash.UUIDv7.generate(),
      name: "edge-01-override",
      enabled: true,
      priority: 10,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_config",
      allowed_ports: [22, 2222],
      scope_type: :device,
      scope_value: "sr:edge-01",
      target_query: ~s(in:devices uid:"sr:edge-01"),
      secret_id: "sec-1",
      ssh_host_key_policy: :skip_verify
    }

    summary_opts = [
      device_resolver: fn uid, _ ->
        {:ok, %{device_uid: uid, host: "192.0.2.1", vendor_syntax: "cisco_ios", agent_id: "agent-1"}}
      end,
      rules_loader: fn _ -> {:ok, [sample_rule]} end,
      target_matcher: fn _, _ -> true end,
      secret_resolver: fn _, _ ->
        {:ok,
         %{
           secret: %NetworkCredentialSecret{username: "netops"},
           value:
             Jason.encode!(%{
               "password" => Ash.UUIDv7.generate(),
               "enable_password" => Ash.UUIDv7.generate()
             })
         }}
      end
    ]

    assert {:ok, op_summary} = Ncm.effective_credential_for_device(operator_scope, "sr:edge-01", summary_opts)
    refute Map.has_key?(op_summary.effective_rule, "target_query")
    refute Map.has_key?(op_summary.effective_rule, "scope_value")
    refute Map.has_key?(op_summary.effective_rule, "allowed_ports")
    refute Map.has_key?(op_summary.effective_rule, "ssh_host_key_policy")
    refute Map.has_key?(op_summary.effective_rule, "has_enable_password")

    assert {:ok, mgr_summary} = Ncm.effective_credential_for_device(manager_scope, "sr:edge-01", summary_opts)
    assert mgr_summary.effective_rule["has_enable_password"] == true
    refute Map.has_key?(mgr_summary.effective_rule, "target_query")

    # LiveView preserves async lookup errors distinctly from an empty chain and renders unavailable state.
    fake_socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, effective_credential: nil}}

    assert {:noreply, err_socket} =
             NcmIndexLive.handle_async(:ncm_effective_credential, {:ok, {:error, :inventory_down}}, fake_socket)

    assert err_socket.assigns.effective_credential == {:error, :inventory_down}

    assert {:noreply, exit_socket} =
             NcmIndexLive.handle_async(:ncm_effective_credential, {:exit, :timeout}, fake_socket)

    assert exit_socket.assigns.effective_credential == {:error, :timeout}

    err_html =
      Phoenix.LiveViewTest.render_component(&CredentialComponents.effective_credential_panel/1,
        device_uid: "sr:edge-01",
        effective_credential: {:error, :inventory_down},
        can_run_diag: true,
        can_manage_credentials: true,
        show_override_form: false,
        override_form: Phoenix.Component.to_form(%{}, as: :credential_override)
      )

    assert err_html =~ ~s(id="ncm-effective-credential-error")
    refute err_html =~ "No matching NCM credential rule"

    html =
      Phoenix.LiveViewTest.render_component(&CredentialComponents.effective_credential_panel/1,
        device_uid: "sr:edge-01",
        effective_credential: %{
          effective_rule: %{
            "name" => "edge-01-override",
            "specificity" => "device_override",
            "scope_type" => "device",
            "auth_method" => "username_password",
            "purpose" => "ncm_config",
            "port" => 22,
            "has_enable_password" => true
          },
          fallback_rules: [%{"rule_id" => "r2"}]
        },
        can_run_diag: true,
        can_manage_credentials: true,
        show_override_form: true,
        override_form: Phoenix.Component.to_form(%{}, as: :credential_override)
      )

    assert html =~ ~s(id="ncm-effective-credential-panel")
    assert html =~ "Device Override"
    assert html =~ "enable password: configured"
    assert html =~ ~s(id="ncm-test-access")
    assert html =~ ~s(id="ncm-credential-override-form")
  end

  test "probe_capabilities rejects all raw credential fields and preview endpoints enforce RBAC and variable validation" do
    diag_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :operator, email: "op@example.net"},
      permissions: MapSet.new(["ncm.diagnostics.run"])
    }

    for bad_key <- [
          "password",
          "client_cert_pem",
          "client_key_pem",
          "ca_cert_pem",
          "private_key_pem"
        ] do
      bad_conn =
        build_conn()
        |> Plug.Conn.assign(:current_scope, diag_scope)
        |> NcmController.probe_capabilities(%{
          "device_uid" => "sr:leaf-01",
          bad_key => Ash.UUIDv7.generate()
        })

      assert bad_conn.status == 400
      assert bad_conn.resp_body =~ "raw_credentials_not_allowed"
    end

    viewer_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :viewer, email: "viewer@example.net"},
      permissions: MapSet.new(["devices.view"])
    }

    preview_conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, viewer_scope)
      |> NcmController.preview_script(%{"id" => Ecto.UUID.generate(), "variables" => %{}})

    assert preview_conn.status == 403

    diag_preview_conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, viewer_scope)
      |> NcmController.preview_diagnostic(%{"id" => Ecto.UUID.generate(), "variables" => %{}})

    assert diag_preview_conn.status == 403

    reader_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :operator, email: "reader@example.net"},
      permissions: MapSet.new(["ncm.configs.view"])
    }

    bad_vars_script =
      build_conn()
      |> Plug.Conn.assign(:current_scope, reader_scope)
      |> NcmController.preview_script(%{"id" => Ecto.UUID.generate(), "variables" => "{bad-json"})

    assert bad_vars_script.status == 422

    bad_vars_diag =
      build_conn()
      |> Plug.Conn.assign(:current_scope, reader_scope)
      |> NcmController.preview_diagnostic(%{"id" => Ecto.UUID.generate(), "variables" => "{bad-json"})

    assert bad_vars_diag.status == 422
  end

  test "NarrowScopes grants script and diagnostic previews to ncm.read and capabilities to ncm.operate only" do
    alias ServiceRadarWebNGWeb.Auth.NarrowScopes

    script_id = Ecto.UUID.generate()
    diag_id = Ecto.UUID.generate()
    script_preview_path = "/api/v1/ncm/scripts/#{script_id}/preview"
    diag_preview_path = "/api/v1/ncm/diagnostics/#{diag_id}/preview"
    caps_path = "/api/v1/ncm/capabilities"

    assert NarrowScopes.allowed?(["ncm.read"], "POST", script_preview_path)
    assert NarrowScopes.allowed?(["ncm.read"], "POST", diag_preview_path)
    assert NarrowScopes.allowed?(["ncm.read"], "GET", caps_path)
    refute NarrowScopes.allowed?(["ncm.read"], "POST", caps_path)
    assert NarrowScopes.allowed?(["ncm.operate"], "POST", caps_path)
    refute NarrowScopes.allowed?(["devices.view"], "GET", caps_path)
    refute NarrowScopes.allowed?(["devices.view"], "POST", script_preview_path)
    refute NarrowScopes.allowed?(["devices.view"], "POST", diag_preview_path)
    refute NarrowScopes.allowed?(["ncm.operate"], "POST", diag_preview_path)
  end

  test "Semantic Path Diff, Capabilities eligibility, Unknown badge, and reader-accessible previews render accurately" do
    alias ServiceRadarWebNGWeb.NcmLive.CapabilitiesComponents
    alias ServiceRadarWebNGWeb.NcmLive.DiffComponents
    alias ServiceRadarWebNGWeb.NcmLive.ScriptsComponents

    require Phoenix.LiveViewTest

    semantic_html =
      Phoenix.LiveViewTest.render_component(&DiffComponents.compare_panel/1,
        diff_form: Phoenix.Component.to_form(%{}, as: :diff),
        revisions: [],
        diff_mode: "semantic",
        diff_result: %{
          "mode" => "semantic",
          "added_count" => 1,
          "removed_count" => 0,
          "changed_count" => 1,
          "entries" => [
            %{
              "path" => "/interfaces/interface[name=Ethernet1]/config/mtu",
              "change_type" => "changed",
              "old_value" => 1500,
              "new_value" => 9216
            }
          ]
        }
      )

    assert semantic_html =~ ~s(id="ncm-semantic-diff")
    assert semantic_html =~ "/interfaces/interface[name=Ethernet1]/config/mtu"
    assert semantic_html =~ "9216"

    unknown_badge =
      Phoenix.LiveViewTest.render_component(&CapabilitiesComponents.transport_badge/1,
        transport_used: nil,
        config_format: "cli_text"
      )

    assert unknown_badge =~ "Unknown / Legacy"
    refute unknown_badge =~ "SSH / Chasm"

    caps_html =
      Phoenix.LiveViewTest.render_component(&CapabilitiesComponents.capabilities_panel/1,
        device_uid: "sr:leaf-01",
        capabilities: %{
          "supported" => false,
          "config_eligibility" => "unverified",
          "error_code" => "no_matching_credential_rule",
          "error_detail" => "Missing gnmi_config credential"
        },
        can_run_diag: true
      )

    assert caps_html =~ "Config Eligibility: Unverified"
    assert caps_html =~ "Not Verified / Unsupported"
    assert caps_html =~ "Missing gnmi_config credential"

    reader_scripts_html =
      Phoenix.LiveViewTest.render_component(&ScriptsComponents.scripts_panel/1,
        scripts: [],
        script_options: [],
        vendor_options: [],
        can_exec_script: false,
        script_form: Phoenix.Component.to_form(%{}, as: :script),
        launch_script_form: Phoenix.Component.to_form(%{}, as: :launch_script),
        preview_variables_json: ~s({"iface":"Ethernet1"}),
        script_preview: %{
          execution_kind: "gnmi_set",
          operations: [%{"op" => "update", "path" => "/interfaces/interface[name=Ethernet1]/config"}]
        }
      )

    assert reader_scripts_html =~ ~s(id="ncm-script-preview")
    assert reader_scripts_html =~ ~s(id="ncm-script-preview-vars-form")
    refute reader_scripts_html =~ ~s(id="ncm-launch-script-form")
  end

  test "transport badges reflect format, capture rejects malformed gNMI params, capabilities write toggle enforces RBAC/scope, and Device Details + YANG editors render" do
    alias ServiceRadarWebNGWeb.Auth.NarrowScopes
    alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponents
    alias ServiceRadarWebNGWeb.NcmLive.CapabilitiesComponents
    alias ServiceRadarWebNGWeb.NcmLive.Forms
    alias ServiceRadarWebNGWeb.NcmLive.ScriptsComponents

    require Phoenix.LiveViewTest

    # Transport + format badges distinguish gNMI ASCII vs YANG JSON vs YANG JSON_IETF.
    ascii_badge =
      Phoenix.LiveViewTest.render_component(&CapabilitiesComponents.transport_badge/1,
        transport_used: "gnmi",
        config_format: "cli_text"
      )

    assert ascii_badge =~ "gNMI / ASCII (CLI)"
    refute ascii_badge =~ "gNMI / YANG"

    json_badge =
      Phoenix.LiveViewTest.render_component(&CapabilitiesComponents.transport_badge/1,
        transport_used: "gnmi",
        config_format: "yang_json"
      )

    assert json_badge =~ "gNMI / YANG JSON"

    # Capabilities panel renders write toggle when can_restore && read_verified.
    write_caps_html =
      Phoenix.LiveViewTest.render_component(&CapabilitiesComponents.capabilities_panel/1,
        device_uid: "sr:leaf-01",
        capabilities: %{
          "supported" => true,
          "read_verified" => true,
          "device_write_enabled" => false,
          "profile_write_enabled" => true,
          "config_eligibility" => "write_enabled"
        },
        can_run_diag: true,
        can_restore: true
      )

    assert write_caps_html =~ ~s(id="ncm-toggle-gnmi-write")
    assert write_caps_html =~ "Enable gNMI Writes"
    assert write_caps_html =~ "Write granted by matching NCM profile"

    # NarrowScopes & controller enforce ncm.restore / ncm.configs.restore on PATCH /api/v1/ncm/capabilities.
    assert NarrowScopes.allowed?(["ncm.restore"], "PATCH", "/api/v1/ncm/capabilities")
    refute NarrowScopes.allowed?(["ncm.operate"], "PATCH", "/api/v1/ncm/capabilities")
    refute NarrowScopes.allowed?(["ncm.read"], "PATCH", "/api/v1/ncm/capabilities")

    operate_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :operator, email: "op@example.net"},
      permissions: MapSet.new(["ncm.diagnostics.run", "ncm.scripts.execute"])
    }

    forbid_conn =
      build_conn()
      |> Plug.Conn.assign(:current_scope, operate_scope)
      |> NcmController.update_capabilities(%{"device_uid" => "sr:leaf-01", "write_enabled" => true})

    assert forbid_conn.status == 403

    # Capture API validates malformed gnmi_paths, empty gnmi_paths, and bad ports before launching.
    for bad_params <- [
          %{"device_uid" => "sr:leaf-01", "gnmi_paths" => "/system/config"},
          %{"device_uid" => "sr:leaf-01", "gnmi_paths" => []},
          %{"device_uid" => "sr:leaf-01", "gnmi_paths" => ["/interfaces/interface[name=unclosed"]},
          %{"device_uid" => "sr:leaf-01", "gnmi_port" => "bad-port"}
        ] do
      bad_cap =
        build_conn()
        |> Plug.Conn.assign(:current_scope, operate_scope)
        |> NcmController.capture(bad_params)

      assert bad_cap.status == 422
    end

    # Device Details Network sub-tabs include the Configs link navigating to /devices/:uid/configs.
    tabs_html =
      Phoenix.LiveViewTest.render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:leaf-01"},
        active_tab: "configs",
        configs_tab_visible: true
      )

    assert tabs_html =~ ~s(id="device-configs-tab")
    assert tabs_html =~ "/devices/sr%3Aleaf-01/configs"

    # Structured YANG operation and diagnostic path editors render and decode structured form params.
    editor_scripts_html =
      Phoenix.LiveViewTest.render_component(&ScriptsComponents.scripts_panel/1,
        scripts: [],
        script_options: [],
        vendor_options: [{"arista_eos", "arista_eos"}],
        can_exec_script: true,
        script_form: Phoenix.Component.to_form(%{}, as: :script),
        launch_script_form: Phoenix.Component.to_form(%{}, as: :launch_script),
        gnmi_op_rows: [Forms.default_gnmi_op_row()]
      )

    assert editor_scripts_html =~ ~s(id="ncm-yang-op-editor")
    assert editor_scripts_html =~ ~s(id="ncm-yang-op-row-0")

    editor_diags_html =
      Phoenix.LiveViewTest.render_component(&ScriptsComponents.diagnostics_panel/1,
        diagnostics: [],
        diagnostic_options: [],
        vendor_options: [{"arista_eos", "arista_eos"}],
        can_run_diag: true,
        diagnostic_form: Phoenix.Component.to_form(%{}, as: :diagnostic),
        launch_diagnostic_form: Phoenix.Component.to_form(%{}, as: :launch_diagnostic),
        gnmi_diag_paths: ["/system/config"]
      )

    assert editor_diags_html =~ ~s(id="ncm-yang-path-editor")
    assert editor_diags_html =~ ~s(id="ncm-yang-path-row-0")

    assert {:ok,
            [
              %{
                "op" => "replace",
                "origin" => "openconfig",
                "path" => "/system/config",
                "value_template" => %{"hostname" => "$h"}
              }
            ]} =
             Forms.decode_gnmi_ops_from_params(%{
               "gnmi_ops" => %{
                 "0" => %{
                   "op" => "replace",
                   "origin" => "openconfig",
                   "path" => "/system/config",
                   "value_template" => ~s({"hostname":"$h"})
                 }
               }
             })

    assert ["/system/config", "/interfaces/interface[name=$iface]/state"] ==
             Forms.decode_gnmi_paths_from_params(%{
               "gnmi_path_rows" => %{"0" => "/system/config", "1" => "/interfaces/interface[name=$iface]/state"}
             })

    refute editor_scripts_html =~ "gnmi_operations_json"
    refute editor_diags_html =~ "Advanced gNMI Paths"
    assert {:ok, []} == Forms.decode_gnmi_ops_from_params(%{"gnmi_operations_json" => ~s([{"op":"delete","path":"/"}])})
    assert [] == Forms.decode_gnmi_paths_from_params(%{"gnmi_paths" => "/system/config"})

    for bad_enc <- ["json", "ascii"] do
      bad_enc_cap =
        build_conn()
        |> Plug.Conn.assign(:current_scope, operate_scope)
        |> NcmController.capture(%{"device_uid" => "sr:leaf-01", "gnmi_encoding" => bad_enc})

      assert bad_enc_cap.status == 422
    end

    target_json =
      ServiceRadarWebNGWeb.Api.NcmController.Presenters.target_json(%{
        id: Ecto.UUID.generate(),
        execution_id: Ecto.UUID.generate(),
        device_uid: "sr:edge-01",
        host: "192.0.2.10",
        vendor_syntax: "cisco_ios",
        transport_used: "ssh",
        config_format: "cli_text",
        rollback_paths: [],
        dispatched_return_id: nil,
        dispatched_phase: nil,
        dispatched_at: nil,
        reconciliation_snapshot_revision_id: nil,
        is_canary: true,
        state: :completed,
        return_id: nil,
        attempt_count: 1,
        pre_revision_id: nil,
        post_revision_id: nil,
        output_body: nil,
        redacted_trace: nil,
        last_error: nil,
        started_at: nil,
        completed_at: nil,
        metadata: %{"transport_reason" => "auto_fallback_ssh_needs_probe"}
      })

    assert target_json["transport_reason"] == "auto_fallback_ssh_needs_probe"
    assert target_json["needs_gnmi_probe"] == true

    needs_probe_caps_html =
      Phoenix.LiveViewTest.render_component(&CapabilitiesComponents.capabilities_panel/1,
        device_uid: "sr:edge-01",
        capabilities: %{
          "supported" => false,
          "probe_status" => "unprobed",
          "config_eligibility" => "unverified",
          "gnmi_candidate" => true,
          "needs_probe" => true
        },
        can_run_diag: true
      )

    assert needs_probe_caps_html =~ ~s(id="ncm-gnmi-needs-probe-badge")
  end

  test "NcmLive.Index interactions exercise mode switches, redacted previews, stale-preview clearing, absent-stanza semantic diff, and capability actions" do
    alias Phoenix.LiveView.Socket
    alias ServiceRadar.NetworkConfig.Diagnostic
    alias ServiceRadar.NetworkConfig.Revision
    alias ServiceRadar.NetworkConfig.Script
    alias ServiceRadarWebNGWeb.NcmLive.Index

    defmodule LiveProbeStub do
      @moduledoc false
      def probe(%{"device_uid" => uid}, _opts) do
        {:ok,
         %{
           "device_uid" => uid,
           "supported" => true,
           "probe_status" => "succeeded",
           "read_verified" => true,
           "write_enabled" => false,
           "device_write_enabled" => false,
           "config_eligibility" => "read_verified",
           "gnmi_version" => "0.10.0",
           "supported_encodings" => ["JSON_IETF"],
           "supported_models" => [
             %{"name" => "openconfig-interfaces", "organization" => "OpenConfig", "version" => "3.0.0"}
           ]
         }}
      end

      def set_write_enabled(uid, enabled?, _opts) do
        {:ok,
         %{
           "device_uid" => uid,
           "supported" => true,
           "probe_status" => "succeeded",
           "read_verified" => true,
           "write_enabled" => enabled?,
           "device_write_enabled" => enabled?,
           "config_eligibility" => if(enabled?, do: "write_enabled", else: "read_verified")
         }}
      end
    end

    defmodule LiveScriptStub do
      @moduledoc false
      def get_by_id("script-gnmi-1", _opts) do
        {:ok,
         %Script{
           id: "script-gnmi-1",
           name: "Set BGP Neighbor",
           execution_kind: "gnmi_set",
           cli_template: "",
           variables: [
             %{"name" => "peer_ip", "type" => "ipv4", "required" => true},
             %{"name" => "bgp_md5", "type" => "string", "required" => true, "secret" => true}
           ],
           gnmi_operations: [
             %{
               "op" => "update",
               "origin" => "openconfig",
               "path" =>
                 "/network-instances/network-instance[name=default]/protocols/protocol[identifier=BGP][name=BGP]/bgp/neighbors/neighbor[neighbor-address=$peer_ip]/config",
               "encoding" => "json_ietf",
               "value_template" => %{"auth-password" => "$bgp_md5", "description" => "peer-$peer_ip"}
             }
           ]
         }}
      end
    end

    defmodule LiveDiagStub do
      @moduledoc false
      def get_by_id("diag-gnmi-1", _opts) do
        {:ok,
         %Diagnostic{
           id: "diag-gnmi-1",
           name: "Inspect Interface",
           execution_kind: "gnmi_get",
           cli_template: "",
           gnmi_origin: "openconfig",
           gnmi_paths: ["/interfaces/interface[name=$iface]/config"],
           gnmi_data_type: "CONFIG",
           gnmi_encoding: "json_ietf",
           variables: [
             %{"name" => "iface", "type" => "string", "required" => true},
             %{"name" => "secret_tok", "type" => "string", "required" => false, "secret" => true}
           ]
         }}
      end
    end

    defmodule LiveRevStub do
      @moduledoc false
      def get_by_id("rev-from", _opts) do
        {:ok, %Revision{id: "rev-from", config_format: "yang_json_ietf", body: ~s({"interfaces":{"interface":[]}})}}
      end

      def get_by_id("rev-to", _opts) do
        {:ok,
         %Revision{
           id: "rev-to",
           config_format: "yang_json_ietf",
           body: ~s({"interfaces":{"interface":[{"name":"Ethernet1","config":{"mtu":9216}}]}})
         }}
      end
    end

    defmodule LiveStanzaStub do
      @moduledoc false
      def list_by_revision("rev-from", _opts), do: {:ok, []}

      def list_by_revision("rev-to", _opts) do
        {:ok,
         [
           %{
             stanza_kind: "interface",
             parent_stanza_key: nil,
             stanza_key: "Ethernet1",
             yang_path: "/interfaces/interface[name=Ethernet1]",
             body: Jason.encode!(%{"config" => %{"mtu" => 9216}})
           }
         ]}
      end
    end

    prev_probe = Application.get_env(:serviceradar_web_ng, :ncm_capabilities_probe)
    prev_res = Application.get_env(:serviceradar_web_ng, :ncm_query_resources)

    Application.put_env(:serviceradar_web_ng, :ncm_capabilities_probe, LiveProbeStub)

    Application.put_env(:serviceradar_web_ng, :ncm_query_resources, %{
      script: LiveScriptStub,
      diagnostic: LiveDiagStub,
      revision: LiveRevStub,
      stanza: LiveStanzaStub
    })

    on_exit(fn ->
      if prev_probe,
        do: Application.put_env(:serviceradar_web_ng, :ncm_capabilities_probe, prev_probe),
        else: Application.delete_env(:serviceradar_web_ng, :ncm_capabilities_probe)

      if prev_res,
        do: Application.put_env(:serviceradar_web_ng, :ncm_query_resources, prev_res),
        else: Application.delete_env(:serviceradar_web_ng, :ncm_query_resources)
    end)

    full_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), role: :admin, email: "admin@example.net"},
      permissions:
        MapSet.new([
          "ncm.configs.view",
          "ncm.diagnostics.run",
          "ncm.scripts.execute",
          "ncm.configs.restore"
        ])
    }

    base_socket = %Socket{
      assigns: %{__changed__: %{}, flash: %{}, current_scope: full_scope},
      private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
    }

    {:ok, mounted} = Index.mount(%{}, %{}, base_socket)
    {:noreply, socket} = Index.handle_params(%{"tab" => "scripts", "device_uid" => "sr:leaf-01"}, "", mounted)

    # Interactive YANG script/diagnostic editor events update structured rows.
    {:noreply, socket} = Index.handle_event("add_gnmi_op", %{}, socket)
    assert length(socket.assigns.gnmi_op_rows) == 1
    {:noreply, socket} = Index.handle_event("remove_gnmi_op", %{"index" => "0"}, socket)
    assert socket.assigns.gnmi_op_rows == []

    {:noreply, socket} = Index.handle_event("add_gnmi_diag_path", %{}, socket)
    assert socket.assigns.gnmi_diag_paths == ["/system/config"]
    {:noreply, socket} = Index.handle_event("remove_gnmi_diag_path", %{"index" => "0"}, socket)
    assert socket.assigns.gnmi_diag_paths == []

    # Script preview executes through Ncm.preview_script, redacts secrets, and clears stale previews.
    secret_val = Ash.UUIDv7.generate()
    vars_json = Jason.encode!(%{"peer_ip" => "192.0.2.2", "bgp_md5" => secret_val})

    {:noreply, socket} =
      Index.handle_event("update_preview_variables", %{"preview" => %{"variables_json" => vars_json}}, socket)

    {:noreply, socket} = Index.handle_event("preview_script", %{"id" => "script-gnmi-1"}, socket)

    assert socket.assigns.script_preview["dry_run"] == true

    assert [%{"value_json" => %{"auth-password" => "[REDACTED]", "description" => "peer-192.0.2.2"}}] =
             socket.assigns.script_preview["gnmi_operations"]

    refute Jason.encode!(socket.assigns.script_preview) =~ secret_val

    {:noreply, socket} =
      Index.handle_event("update_preview_variables", %{"preview" => %{"variables_json" => "{bad-json"}}, socket)

    assert socket.assigns.script_preview == nil

    {:noreply, socket} = Index.handle_event("preview_script", %{"id" => "script-gnmi-1"}, socket)
    assert socket.assigns.script_preview == nil
    assert socket.assigns.flash["error"] =~ "Preview failed"

    # Diagnostic preview executes through Ncm.preview_diagnostic and clears stale preview on error.
    diag_tok = Ash.UUIDv7.generate()
    diag_vars = Jason.encode!(%{"iface" => "Ethernet1", "secret_tok" => diag_tok})

    {:noreply, socket} =
      Index.handle_event("update_preview_variables", %{"preview" => %{"variables_json" => diag_vars}}, socket)

    {:noreply, socket} = Index.handle_event("preview_diagnostic", %{"id" => "diag-gnmi-1"}, socket)

    assert socket.assigns.diagnostic_preview["gnmi_get"]["gnmi_encoding"] == "json_ietf"
    assert socket.assigns.diagnostic_preview["gnmi_get"]["gnmi_paths"] == ["/interfaces/interface[name=Ethernet1]/config"]
    refute Jason.encode!(socket.assigns.diagnostic_preview) =~ diag_tok

    {:noreply, socket} =
      Index.handle_event("preview_diagnostic", %{"id" => "diag-gnmi-1", "variables_json" => "{}"}, socket)

    assert socket.assigns.diagnostic_preview == nil

    # Switching to semantic diff must not report a root removal for an absent stanza.
    diff_params = %{
      "from" => "rev-from",
      "to" => "rev-to",
      "stanza_kind" => "interface",
      "parent_stanza_key" => "",
      "stanza_key" => "Ethernet1"
    }

    socket = Phoenix.Component.assign(socket, :diff_form, Phoenix.Component.to_form(diff_params, as: :diff))
    {:noreply, socket} = Index.handle_event("set_diff_mode", %{"mode" => "semantic"}, socket)

    assert socket.assigns.diff_mode == "semantic"
    assert socket.assigns.diff_result["mode"] == "semantic"
    assert socket.assigns.diff_result["removed_count"] == 0
    assert socket.assigns.diff_result["added_count"] == 1

    assert [
             %{
               "path" => "/interfaces/interface[name=Ethernet1]/config/mtu",
               "change_type" => "added",
               "new_value" => 9216
             }
           ] =
             socket.assigns.diff_result["entries"]

    # Capability probe and write toggle events execute through Ncm and enforce RBAC.
    {:noreply, socket} = Index.handle_event("probe_capabilities", %{"device_uid" => "sr:leaf-01"}, socket)
    assert socket.assigns.gnmi_capabilities["config_eligibility"] == "read_verified"

    {:noreply, socket} =
      Index.handle_event("toggle_gnmi_write", %{"device_uid" => "sr:leaf-01", "enabled" => "true"}, socket)

    assert socket.assigns.gnmi_capabilities["config_eligibility"] == "write_enabled"
    assert socket.assigns.gnmi_capabilities["write_enabled"] == true

    no_restore_scope = %{full_scope | permissions: MapSet.new(["ncm.configs.view", "ncm.diagnostics.run"])}
    no_restore_socket = Phoenix.Component.assign(socket, :current_scope, no_restore_scope)

    {:noreply, denied_socket} =
      Index.handle_event("toggle_gnmi_write", %{"device_uid" => "sr:leaf-01", "enabled" => "false"}, no_restore_socket)

    assert denied_socket.assigns.flash["error"] =~ "ncm.configs.restore"
    assert denied_socket.assigns.gnmi_capabilities["write_enabled"] == true
  end

  test "external NCM provenance presenters, masked revision guard UI, and profile cut-over toggle render properly" do
    alias ServiceRadarWebNGWeb.Api.NcmController.Presenters
    alias ServiceRadarWebNGWeb.NcmLive.BackupsComponents
    alias ServiceRadarWebNGWeb.NcmLive.CapabilitiesComponents
    alias ServiceRadarWebNGWeb.NcmLive.ProfilesComponents

    require Phoenix.LiveViewTest

    rev = %ServiceRadar.NetworkConfig.Revision{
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

    profile = %ServiceRadar.NetworkConfig.Profile{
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

    profile_json = Presenters.profile_json(profile)
    assert profile_json["supersede_external_ncm"] == true

    badge_html =
      Phoenix.LiveViewTest.render_component(&CapabilitiesComponents.transport_badge/1,
        transport_used: "external_ncm",
        config_format: "cli_text",
        source: "wasm:opentext-nom"
      )

    assert badge_html =~ "Wasm: opentext-nom"

    unmasked = %{rev | id: Ash.UUIDv7.generate(), secrets_masked: false}

    backups_html =
      Phoenix.LiveViewTest.render_component(&BackupsComponents.backups_panel/1,
        revisions: [rev, unmasked],
        selected_revision: nil,
        stanzas: [],
        can_restore: true
      )

    assert backups_html =~ "Secrets Masked"
    assert backups_html =~ "ext: 998123"
    doc = LazyHTML.from_fragment(backups_html)
    disabled_restore = LazyHTML.query(doc, "button[disabled]")
    assert Enum.count(disabled_restore) == 1
    enabled_restore = LazyHTML.query(doc, ~s|button[phx-click="restore_revision"]|)
    assert Enum.count(enabled_restore) == 1

    profiles_html =
      Phoenix.LiveViewTest.render_component(&ProfilesComponents.profiles_panel/1,
        profiles: [profile],
        profile_form: Phoenix.Component.to_form(%{"supersede_external_ncm" => true}, as: :profile),
        vendor_options: [{"arista_eos", "arista_eos"}],
        can_manage: true
      )

    assert profiles_html =~ "Supersedes External NCM"
    assert profiles_html =~ "Supersede external NCM imports"
    assert profiles_html =~ ~s(id="ncm-toggle-supersede-#{profile.id}")
  end
end
