defmodule ServiceRadarWebNG.CatalogStageDashboardPackagesTest do
  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Catalog
  alias ServiceRadarWebNG.Dashboards.Packages, as: DashboardPackages
  alias ServiceRadarWebNGWeb.Admin.DashboardPackageLive.Index, as: DashboardPackageLive

  @moduletag :db_free

  @user_id "00000000-0000-4000-8000-000000000981"
  @package_id "00000000-0000-4000-8000-000000000982"

  defmodule AuditSpy do
    @moduledoc false
    def write_async(opts) do
      if pid = Process.get(:audit_spy_pid), do: send(pid, {:audit_event, opts})
      :ok
    end
  end

  setup do
    Process.put(:audit_spy_pid, self())
    :ok
  end

  test "fails closed with :forbidden unless caller holds both catalog.packs.install and dashboards.packages.publish" do
    tree = build_bundled_dashboard_pack("export default function mount() { return {}; }\n")

    publisher = fn _manifest, _renderer, _opts ->
      flunk("package_publisher must not be called when unauthorized")
    end

    for perms <- [[], ["catalog.packs.install"], ["dashboards.packages.publish"]] do
      scope = scope_with_permissions(perms)

      assert {:error, :forbidden} =
               Catalog.stage_dashboard_packages(tree,
                 scope: scope,
                 package_publisher: publisher,
                 audit_writer: AuditSpy
               )
    end

    refute_received {:audit_event, _}
  end

  test "stages bundled dashboard package with enable_route: false, provenance metadata, and redacted audit event" do
    renderer_js = "export default function mount() { return { ok: true }; }\n"
    tree = build_bundled_dashboard_pack(renderer_js)
    parent = self()
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    publisher = fn manifest_bytes, renderer_bytes, opts ->
      send(parent, {:publish_call, manifest_bytes, renderer_bytes, opts})

      {:ok,
       %{
         package: %{
           id: @package_id,
           dashboard_id: "io.example.ops-dashboard",
           version: "0.1.0",
           status: :staged,
           verification_status: "verified",
           content_hash: PackManifest.sha256_hex(renderer_bytes)
         },
         instance: nil,
         result: :written
       }}
    end

    dash_manifest = Jason.decode!(tree["dashboard_packages/example/manifest.json"])

    loader = fn "io.example.ops-dashboard" ->
      [
        %{
          id: @package_id,
          dashboard_id: "io.example.ops-dashboard",
          version: "0.1.0",
          status: :staged,
          verification_status: "verified",
          wasm_object_key: "dashboards/ops/0.1.0/renderer.js",
          content_hash: PackManifest.sha256_hex(renderer_js),
          manifest: dash_manifest
        }
      ]
    end

    assert {:ok, result} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: publisher,
               audit_writer: AuditSpy,
               dashboard_packages_loader: loader
             )

    assert_received {:publish_call, manifest_bytes, ^renderer_js, opts}
    assert Jason.decode!(manifest_bytes)["id"] == "io.example.ops-dashboard"
    assert Keyword.fetch!(opts, :enable_route) == false
    assert Keyword.fetch!(opts, :report_partial_commit) == true
    assert Keyword.fetch!(opts, :source_type) == :upload

    assert %{
             "solution_pack" => %{
               "pack_id" => "io.example.bundled-dash",
               "pack_version" => "0.1.0",
               "pack_slug" => "bundled-dash",
               "manifest_file" => "dashboard_packages/example/manifest.json",
               "renderer_file" => "dashboard_packages/example/renderer.js"
             }
           } = Keyword.fetch!(opts, :source_metadata)

    assert result.pack_id == "io.example.bundled-dash"
    assert result.pack_version == "0.1.0"
    assert [%{id: @package_id, status: :staged, verification_status: "verified", result: :written}] = result.staged
    assert result.dependency_report.ready? == false

    assert [%{status: :staged_approval_required, review_path: "/settings/dashboards/packages"}] =
             result.dependency_report.dashboard_dependencies

    assert_received {:audit_event, audit_opts}
    assert Keyword.fetch!(audit_opts, :action) == :create
    assert Keyword.fetch!(audit_opts, :resource_type) == "solution_pack"
    details = Keyword.fetch!(audit_opts, :details)
    assert details.action == "solution_pack.stage_dashboard_packages"
    refute inspect(details) =~ "function mount"
  end

  test "propagates version_already_published without emitting a success audit event" do
    tree = build_bundled_dashboard_pack("export default function mount() { return 1; }\n")
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    publisher = fn _manifest, _renderer, _opts ->
      {:error,
       {:version_already_published,
        %{dashboard_id: "io.example.ops-dashboard", version: "0.1.0", existing_content_hash: "abc"}}}
    end

    assert {:error, {:version_already_published, %{dashboard_id: "io.example.ops-dashboard"}}} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: publisher,
               audit_writer: AuditSpy
             )

    refute_received {:audit_event, _}
  end

  test "emits redacted audit event for committed packages when a later bundled package fails" do
    tree = build_two_package_bundle()
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    publisher = fn manifest_bytes, renderer_bytes, _opts ->
      case Jason.decode!(manifest_bytes)["id"] do
        "io.example.ops-one" ->
          {:ok,
           %{
             package: %{
               id: @package_id,
               dashboard_id: "io.example.ops-one",
               version: "0.1.0",
               status: :staged,
               verification_status: "verified",
               content_hash: PackManifest.sha256_hex(renderer_bytes)
             },
             instance: nil,
             result: :written
           }}

        "io.example.ops-two" ->
          {:error,
           {:version_already_published,
            %{dashboard_id: "io.example.ops-two", version: "0.1.0", existing_content_hash: "deadbeef"}}}
      end
    end

    assert {:error, {:version_already_published, %{dashboard_id: "io.example.ops-two"}}} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: publisher,
               audit_writer: AuditSpy,
               dashboard_packages_loader: fn _ -> [] end
             )

    assert_received {:audit_event, audit_opts}
    details = Keyword.fetch!(audit_opts, :details)
    assert [%{"dashboard_id" => "io.example.ops-one", "status" => "staged"}] = details.staged_packages
    refute inspect(details) =~ "function mount"
  end

  test "reports verification_required for pending outcomes, delegates idempotent enabled packages to publisher, and reports disabled duplicates distinctly" do
    renderer_js = "export default function mount() { return 1; }\n"
    tree = build_bundled_dashboard_pack(renderer_js)
    renderer_sha = PackManifest.sha256_hex(renderer_js)
    dash_manifest = Jason.decode!(tree["dashboard_packages/example/manifest.json"])
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    pending_publisher = fn _manifest, _renderer, _opts ->
      {:ok,
       %{
         package: %{
           id: @package_id,
           dashboard_id: "io.example.ops-dashboard",
           version: "0.1.0",
           status: :staged,
           verification_status: "pending",
           content_hash: renderer_sha
         },
         instance: nil,
         result: :written
       }}
    end

    assert {:error, {:verification_required, %{dashboard_id: "io.example.ops-dashboard", verification_status: "pending"}}} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: pending_publisher,
               audit_writer: AuditSpy,
               dashboard_packages_loader: fn _ -> [] end
             )

    assert_received {:audit_event, _}

    # R19: publisher is ALWAYS called so manifest conflicts and missing-blob repair run.
    enabled_loader = fn "io.example.ops-dashboard" ->
      [
        %{
          id: @package_id,
          dashboard_id: "io.example.ops-dashboard",
          version: "0.1.0",
          status: :enabled,
          verification_status: "verified",
          wasm_object_key: "dashboards/ops/0.1.0/renderer.js",
          content_hash: renderer_sha,
          manifest: dash_manifest
        }
      ]
    end

    idempotent_publisher = fn _manifest, _renderer, _opts ->
      send(self(), :publisher_called_for_enabled)

      {:ok,
       %{
         package: %{
           id: @package_id,
           dashboard_id: "io.example.ops-dashboard",
           version: "0.1.0",
           status: :enabled,
           verification_status: "verified",
           wasm_object_key: "dashboards/ops/0.1.0/renderer.js",
           content_hash: renderer_sha,
           manifest: dash_manifest
         },
         instance: nil,
         result: :idempotent_noop,
         blob_repaired: false
       }}
    end

    assert {:ok,
            %{
              staged: [
                %{
                  id: @package_id,
                  status: :enabled,
                  verification_status: "verified",
                  result: :already_enabled,
                  outcome: "already_enabled"
                }
              ],
              dependency_report: %{ready?: true}
            }} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: idempotent_publisher,
               audit_writer: AuditSpy,
               dashboard_packages_loader: enabled_loader
             )

    assert_received :publisher_called_for_enabled
    refute_received {:audit_event, _}

    # R26: verified disabled duplicate returns disabled_review_required (NOT staged or missing).
    disabled_loader = fn "io.example.ops-dashboard" ->
      [
        %{
          id: @package_id,
          dashboard_id: "io.example.ops-dashboard",
          version: "0.1.0",
          status: :disabled,
          verification_status: "verified",
          wasm_object_key: "dashboards/ops/0.1.0/renderer.js",
          content_hash: renderer_sha,
          manifest: dash_manifest
        }
      ]
    end

    disabled_publisher = fn _manifest, _renderer, _opts ->
      {:ok,
       %{
         package: %{
           id: @package_id,
           dashboard_id: "io.example.ops-dashboard",
           version: "0.1.0",
           status: :disabled,
           verification_status: "verified",
           wasm_object_key: "dashboards/ops/0.1.0/renderer.js",
           content_hash: renderer_sha,
           manifest: dash_manifest
         },
         instance: nil,
         result: :idempotent_noop,
         blob_repaired: false
       }}
    end

    assert {:ok,
            %{
              staged: [
                %{
                  id: @package_id,
                  status: :disabled,
                  verification_status: "verified",
                  result: :disabled_review_required,
                  outcome: "disabled_review_required",
                  review_path: "/settings/dashboards/packages/#{@package_id}"
                }
              ],
              dependency_report: %{
                ready?: false,
                dashboard_dependencies: [
                  %{
                    status: :disabled_approval_required,
                    matched_package_id: @package_id
                  }
                ]
              }
            }} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: disabled_publisher,
               audit_writer: AuditSpy,
               dashboard_packages_loader: disabled_loader
             )

    refute_received {:audit_event, _}
  end

  test "R30: audits partial DB commit on blob storage failure and audits idempotent blob repair on retry" do
    renderer_js = "export default function mount() { return 42; }\n"
    tree = build_bundled_dashboard_pack(renderer_js)
    renderer_sha = PackManifest.sha256_hex(renderer_js)
    dash_manifest = Jason.decode!(tree["dashboard_packages/example/manifest.json"])
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    failing_blob_publisher = fn _manifest, _renderer, opts ->
      assert Keyword.fetch!(opts, :report_partial_commit) == true

      {:error,
       {:partial_commit, :bucket_unavailable,
        %{
          id: @package_id,
          dashboard_id: "io.example.ops-dashboard",
          version: "0.1.0",
          status: :staged,
          verification_status: "verified",
          wasm_object_key: nil,
          content_hash: renderer_sha
        }}}
    end

    assert {:error, :bucket_unavailable} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: failing_blob_publisher,
               audit_writer: AuditSpy
             )

    assert_received {:audit_event, partial_audit}

    assert [
             %{
               "id" => @package_id,
               "dashboard_id" => "io.example.ops-dashboard",
               "result" => "partial_write",
               "blob_repaired" => false
             }
           ] = Keyword.fetch!(partial_audit, :details).staged_packages

    # Retry repairs the missing blob on an enabled package -> emits audit event and restores readiness.
    repair_publisher = fn _manifest, _renderer, _opts ->
      {:ok,
       %{
         package: %{
           id: @package_id,
           dashboard_id: "io.example.ops-dashboard",
           version: "0.1.0",
           status: :enabled,
           verification_status: "verified",
           wasm_object_key: "dashboards/ops/0.1.0/renderer.js",
           content_hash: renderer_sha,
           manifest: dash_manifest
         },
         instance: nil,
         result: :idempotent_noop,
         blob_repaired: true
       }}
    end

    repaired_loader = fn "io.example.ops-dashboard" ->
      [
        %{
          id: @package_id,
          dashboard_id: "io.example.ops-dashboard",
          version: "0.1.0",
          status: :enabled,
          verification_status: "verified",
          wasm_object_key: "dashboards/ops/0.1.0/renderer.js",
          content_hash: renderer_sha,
          manifest: dash_manifest
        }
      ]
    end

    assert {:ok,
            %{
              staged: [
                %{
                  id: @package_id,
                  result: :repaired,
                  outcome: "repaired",
                  blob_repaired: true
                }
              ],
              dependency_report: %{ready?: true}
            }} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: repair_publisher,
               audit_writer: AuditSpy,
               dashboard_packages_loader: repaired_loader
             )

    assert_received {:audit_event, repair_audit}

    assert [
             %{
               "id" => @package_id,
               "dashboard_id" => "io.example.ops-dashboard",
               "result" => "repaired",
               "blob_repaired" => true
             }
           ] = Keyword.fetch!(repair_audit, :details).staged_packages
  end

  test "R28: expected_slug matches manifest slug strictly and rejects manifest id alias" do
    tree = build_bundled_dashboard_pack("export default function mount() { return 1; }\n")
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    publisher = fn _manifest, _renderer, _opts ->
      flunk("publisher must not be called on expected_slug mismatch")
    end

    assert {:error,
            {:pack_slug_mismatch,
             %{
               expected: "io.example.bundled-dash",
               actual_slug: "bundled-dash",
               actual_id: "io.example.bundled-dash"
             }}} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               expected_slug: "io.example.bundled-dash",
               package_publisher: publisher,
               audit_writer: AuditSpy
             )

    refute_received {:audit_event, _}
  end

  test "enforces dashboards.packages.enable (not plugins.approve) in settings LiveView and Dashboards.Packages.enable/2" do
    plugins_only_scope = scope_with_permissions(["plugins.view", "plugins.approve"])
    enable_scope = scope_with_permissions(["dashboards.packages.enable"])

    assert {:error, :forbidden} = DashboardPackages.enable(@package_id, scope: plugins_only_scope)

    disconnected_plugins_socket = %Socket{
      assigns: %{__changed__: %{}, flash: %{}, current_scope: plugins_only_scope},
      transport_pid: nil
    }

    assert {:ok, mounted_plugins} = DashboardPackageLive.mount(%{}, %{}, disconnected_plugins_socket)
    assert mounted_plugins.assigns.can_manage_packages == false

    {:noreply, denied_socket} =
      DashboardPackageLive.handle_event("enable_package", %{"id" => @package_id}, mounted_plugins)

    assert Phoenix.Flash.get(denied_socket.assigns.flash, :error) =~ "permission to enable"

    disconnected_enable_socket = %Socket{
      assigns: %{__changed__: %{}, flash: %{}, current_scope: enable_scope},
      transport_pid: nil
    }

    assert {:ok, mounted_enable} = DashboardPackageLive.mount(%{}, %{}, disconnected_enable_socket)
    assert mounted_enable.assigns.can_manage_packages == true
  end

  test "returns empty staged list without calling publisher when pack bundles no dashboard packages" do
    non_manifest = %{"README.md" => "# Empty Pack\n"}

    manifest = %{
      "pack_format_version" => 1,
      "id" => "io.example.no-dash",
      "slug" => "no-dash",
      "name" => "No Dash",
      "version" => "0.1.0",
      "categories" => ["Infrastructure"],
      "config" => [],
      "credential_slots" => [],
      "plugin_dependencies" => [],
      "resources" => %{"checks" => [], "rules" => [], "dashboards" => []},
      "files" => %{}
    }

    {:ok, _m, tree} = PackManifest.refresh_manifest_digests(manifest, non_manifest)
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    publisher = fn _manifest, _renderer, _opts ->
      flunk("publisher must not be called when there are no bundled dashboard packages")
    end

    assert {:ok, %{pack_id: "io.example.no-dash", staged: [], dependency_report: %{ready?: true}}} =
             Catalog.stage_dashboard_packages(tree,
               scope: scope,
               package_publisher: publisher,
               audit_writer: AuditSpy
             )

    refute_received {:audit_event, _}
  end

  test "rejects tampered renderer bytes before calling publisher" do
    tree = build_bundled_dashboard_pack("export default function mount() { return 1; }\n")
    tampered = Map.put(tree, "dashboard_packages/example/renderer.js", "export default function mount() { return 2; }\n")
    scope = scope_with_permissions(["catalog.packs.install", "dashboards.packages.publish"])

    publisher = fn _manifest, _renderer, _opts ->
      flunk("publisher must not be called when renderer digest fails validation")
    end

    assert {:error, _diagnostics} =
             Catalog.stage_dashboard_packages(tampered,
               scope: scope,
               package_publisher: publisher,
               audit_writer: AuditSpy
             )

    refute_received {:audit_event, _}
  end

  defp build_bundled_dashboard_pack(renderer_js) do
    renderer_sha = PackManifest.sha256_hex(renderer_js)

    dash_manifest =
      Jason.encode!(
        %{
          "schema_version" => 1,
          "id" => "io.example.ops-dashboard",
          "name" => "Example Ops Dashboard",
          "version" => "0.1.0",
          "renderer" => %{
            "kind" => "browser_module",
            "interface_version" => "dashboard-browser-module-v1",
            "artifact" => "renderer.js",
            "sha256" => renderer_sha,
            "trust" => "trusted"
          },
          "data_frames" => [],
          "capabilities" => ["srql.execute"],
          "settings_schema" => %{}
        },
        pretty: true
      )

    non_manifest = %{
      "README.md" => "# Bundled Dashboard Pack\n",
      "dashboard_packages/example/manifest.json" => dash_manifest <> "\n",
      "dashboard_packages/example/renderer.js" => renderer_js
    }

    manifest = %{
      "pack_format_version" => 1,
      "id" => "io.example.bundled-dash",
      "slug" => "bundled-dash",
      "name" => "Bundled Dash",
      "version" => "0.1.0",
      "categories" => ["Infrastructure"],
      "config" => [],
      "credential_slots" => [],
      "plugin_dependencies" => [],
      "resources" => %{
        "checks" => [],
        "rules" => [],
        "dashboards" => [],
        "dashboard_packages" => [
          %{
            "dashboard_id" => "io.example.ops-dashboard",
            "version" => "0.1.0",
            "manifest_file" => "dashboard_packages/example/manifest.json",
            "renderer_file" => "dashboard_packages/example/renderer.js",
            "route_slug" => "example-ops",
            "placement" => "dashboard"
          }
        ]
      },
      "files" => %{}
    }

    {:ok, _m, tree} = PackManifest.refresh_manifest_digests(manifest, non_manifest)
    tree
  end

  defp build_two_package_bundle do
    r1 = "export default function mount() { return 1; }\n"
    r2 = "export default function mount() { return 2; }\n"

    m1 =
      Jason.encode!(
        %{
          "schema_version" => 1,
          "id" => "io.example.ops-one",
          "name" => "Ops One",
          "version" => "0.1.0",
          "renderer" => %{
            "kind" => "browser_module",
            "interface_version" => "dashboard-browser-module-v1",
            "artifact" => "renderer.js",
            "sha256" => PackManifest.sha256_hex(r1),
            "trust" => "trusted"
          },
          "data_frames" => [],
          "capabilities" => ["srql.execute"],
          "settings_schema" => %{}
        },
        pretty: true
      )

    m2 =
      Jason.encode!(
        %{
          "schema_version" => 1,
          "id" => "io.example.ops-two",
          "name" => "Ops Two",
          "version" => "0.1.0",
          "renderer" => %{
            "kind" => "browser_module",
            "interface_version" => "dashboard-browser-module-v1",
            "artifact" => "renderer.js",
            "sha256" => PackManifest.sha256_hex(r2),
            "trust" => "trusted"
          },
          "data_frames" => [],
          "capabilities" => ["srql.execute"],
          "settings_schema" => %{}
        },
        pretty: true
      )

    non_manifest = %{
      "README.md" => "# Two Package Pack\n",
      "dashboard_packages/one/manifest.json" => m1 <> "\n",
      "dashboard_packages/one/renderer.js" => r1,
      "dashboard_packages/two/manifest.json" => m2 <> "\n",
      "dashboard_packages/two/renderer.js" => r2
    }

    manifest = %{
      "pack_format_version" => 1,
      "id" => "io.example.two-dash",
      "slug" => "two-dash",
      "name" => "Two Dash",
      "version" => "0.1.0",
      "categories" => ["Infrastructure"],
      "config" => [],
      "credential_slots" => [],
      "plugin_dependencies" => [],
      "resources" => %{
        "checks" => [],
        "rules" => [],
        "dashboards" => [],
        "dashboard_packages" => [
          %{
            "dashboard_id" => "io.example.ops-one",
            "version" => "0.1.0",
            "manifest_file" => "dashboard_packages/one/manifest.json",
            "renderer_file" => "dashboard_packages/one/renderer.js",
            "route_slug" => "ops-one"
          },
          %{
            "dashboard_id" => "io.example.ops-two",
            "version" => "0.1.0",
            "manifest_file" => "dashboard_packages/two/manifest.json",
            "renderer_file" => "dashboard_packages/two/renderer.js",
            "route_slug" => "ops-two"
          }
        ]
      },
      "files" => %{}
    }

    {:ok, _m, tree} = PackManifest.refresh_manifest_digests(manifest, non_manifest)
    tree
  end

  defp scope_with_permissions(perms) do
    Scope.for_user(
      %{id: @user_id, email: "operator@example.com", role: :operator},
      permissions: MapSet.new(perms)
    )
  end
end
