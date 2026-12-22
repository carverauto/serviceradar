defmodule ServiceRadar.Plugins.LatestApprovedPluginPackageTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.LatestApprovedPluginPackage
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.WasmPluginRolloutArtifact

  test "orders by semantic version, then approval and import time" do
    earlier = ~U[2026-01-01 00:00:00.000000Z]
    later = ~U[2026-02-01 00:00:00.000000Z]

    packages = [
      %{id: "invalid", version: "nightly"},
      %{id: "minor-9", version: "1.9.0", approved_at: later},
      %{id: "prerelease", version: "1.10.0-rc.1", approved_at: later},
      %{id: "approved-earlier", version: "1.10.0", approved_at: earlier},
      %{id: "approved-later", version: "v1.10.0", approved_at: later},
      %{id: "imported-later", version: "1.10.0", approved_at: earlier, imported_at: later},
      %{"id" => "manifest-only", "manifest" => %{"version" => "1.9.1"}}
    ]

    assert packages
           |> LatestApprovedPluginPackage.newest_first()
           |> Enum.map(&(&1[:id] || &1["id"])) == [
             "approved-later",
             "imported-later",
             "approved-earlier",
             "prerelease",
             "manifest-only",
             "minor-9",
             "invalid"
           ]
  end

  test "latest_compatible/2 keeps older agents on compatible baseline packages in a mixed fleet" do
    baseline = %PluginPackage{
      id: "pkg-0-1-6",
      plugin_id: "example-camera",
      version: "0.1.6",
      manifest: %{
        "capabilities" => ["get_config", "log", "submit_result", "http_request"]
      }
    }

    fleet_scale = %PluginPackage{
      id: "pkg-0-2-0",
      plugin_id: "example-camera",
      version: "0.2.0",
      # Even if an admin withholds get_target_page from approved_capabilities,
      # the compiled Wasm binary still statically imports env.get_target_page.
      approved_capabilities: ["get_config", "log", "submit_result", "http_request"],
      manifest: %{
        "capabilities" => [
          "get_config",
          "get_target_page",
          "http_request_batch",
          "emit_inventory_batch",
          "submit_result"
        ]
      }
    }

    packages = [baseline, fleet_scale]

    # Legacy agent without fleet-scale Wasm host imports stays on 0.1.6.
    legacy_caps = ["grpc_request", "sweep", "mapper"]
    assert LatestApprovedPluginPackage.latest_compatible(packages, legacy_caps).id == "pkg-0-1-6"

    assert PluginPackage.missing_agent_capabilities(fleet_scale, legacy_caps) == [
             "get_target_page",
             "http_request_batch",
             "emit_inventory_batch"
           ]

    # Agent advertising get_target_page (which ships with http_request_batch
    # and emit_inventory_batch) receives 0.2.0.
    assert LatestApprovedPluginPackage.latest_compatible(packages, ["get_target_page"]).id ==
             "pkg-0-2-0"

    assert PluginPackage.missing_agent_capabilities(fleet_scale, ["get_target_page"]) == []

    # When only 0.2.0 is approved, an incompatible agent gets nil rather than a broken module.
    assert LatestApprovedPluginPackage.latest_compatible([fleet_scale], legacy_caps) == nil
  end

  test "missing_agent_capabilities/2 and WasmPluginRolloutArtifact.incompatibility/2 gate grpc_request and fleet-scale imports" do
    grpc_pkg = %PluginPackage{
      id: "pkg-grpc",
      plugin_id: "example-grpc",
      version: "1.0.0",
      manifest: %{"capabilities" => ["get_config", "grpc_request", "submit_result"]}
    }

    fleet_pkg = %PluginPackage{
      id: "pkg-fleet",
      plugin_id: "example-camera",
      version: "0.2.0",
      manifest: %{"capabilities" => ["get_config", "get_target_page", "submit_result"]}
    }

    assert PluginPackage.missing_agent_capabilities(grpc_pkg, []) == ["grpc_request"]
    assert PluginPackage.missing_agent_capabilities(grpc_pkg, ["grpc_request"]) == []

    assert WasmPluginRolloutArtifact.incompatibility(fleet_pkg, %{capabilities: ["grpc_request"]}) ==
             "missing_required_agent_capability"

    assert WasmPluginRolloutArtifact.incompatibility(fleet_pkg, %{
             capabilities: ["grpc_request", "get_target_page"]
           }) == nil
  end
end
