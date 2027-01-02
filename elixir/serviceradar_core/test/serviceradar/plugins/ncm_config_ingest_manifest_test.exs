defmodule ServiceRadar.Plugins.NcmConfigIngestManifestTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.Manifest

  @valid_manifest %{
    "id" => "external-ncm-sync",
    "name" => "External NCM Sync",
    "version" => "1.0.0",
    "description" => "Imports staged configs from external NCM",
    "entrypoint" => "run_check",
    "runtime" => "wasi-preview1",
    "capabilities" => ["get_config", "log", "submit_result", "http_request"],
    "permissions" => %{
      "allowed_domains" => ["ncm.example.com"],
      "allowed_ports" => [443]
    },
    "resources" => %{
      "requested_memory_mb" => 32,
      "requested_cpu_ms" => 5000,
      "max_open_connections" => 8
    },
    "outputs" => "serviceradar.plugin_result.v1",
    "schema_version" => 1,
    "display_contract" => %{"schema_version" => 1, "widgets" => ["stat_card"]},
    "source" => %{
      "repo_url" => "https://github.com/example/external-ncm-sync",
      "commit" => "abc123",
      "license" => "Apache-2.0"
    }
  }

  test "ncm-config-ingest:v1 requires artifact-staging:v1 to be declared" do
    without_staging =
      Map.update!(@valid_manifest, "capabilities", &(&1 ++ ["ncm-config-ingest:v1"]))

    assert {:error, errors} = Manifest.from_map(without_staging)
    assert Enum.any?(errors, &(&1 =~ "ncm-config-ingest:v1" and &1 =~ "artifact-staging:v1"))

    with_staging =
      Map.update!(
        @valid_manifest,
        "capabilities",
        &(&1 ++ ["artifact-staging:v1", "ncm-config-ingest:v1"])
      )

    assert {:ok, parsed} = Manifest.from_map(with_staging)
    assert "ncm-config-ingest:v1" in parsed.capabilities
  end
end
