defmodule ServiceRadarWebNG.CatalogStageDashboardPackagesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Catalog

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

    loader = fn "io.example.ops-dashboard" ->
      [
        %{
          id: @package_id,
          dashboard_id: "io.example.ops-dashboard",
          version: "0.1.0",
          status: :staged,
          verification_status: "verified"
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

  defp scope_with_permissions(perms) do
    Scope.for_user(
      %{id: @user_id, email: "operator@example.com", role: :operator},
      permissions: MapSet.new(perms)
    )
  end
end
