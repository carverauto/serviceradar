defmodule ServiceRadar.Inventory.Identity.FenceEnforcementTest.EndpointInventory do
  @moduledoc false

  import ExUnit.Assertions
  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Fixtures

  alias ServiceRadar.Infrastructure.Agent, as: AgentRecord
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.EndpointInventoryIngestor
  alias ServiceRadar.Repo

  def merge_before_write(ctx) do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-endpoint-source")
    survivor = seed!(ctx, "fence-endpoint-survivor")
    agent_id = "fence-endpoint-agent-#{System.unique_integer([:positive])}"
    scan_id = "fence-endpoint-scan-#{System.unique_integer([:positive])}"

    register_endpoint_agent!(actor, agent_id, source.uid)

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      endpoint_inventory_after_pin: once_fun(fn -> merge!(source.uid, survivor.uid, actor) end)
    })

    payload = endpoint_scan_payload(agent_id, scan_id, source.uid)

    assert {:ok, result} =
             EndpointInventoryIngestor.ingest_report(payload,
               actor: actor,
               upload_object: fn _key, _body, _opts -> {:error, :not_configured} end
             )

    source_uid = source.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :endpoint_inventory_ingestor, device_id: ^source_uid}}

    refute_received {:fence, :abandoned, %{pipeline: :endpoint_inventory_ingestor}}

    assert result.device_uid == survivor.uid
    assert endpoint_scan_device_uids(agent_id) == [survivor.uid]
    assert endpoint_package_device_uids(agent_id) == [survivor.uid]
    assert endpoint_row_count("endpoint_inventory_scans", source.uid) == 0
    assert endpoint_row_count("endpoint_inventory_packages", source.uid) == 0
  end

  def repeated_transition(ctx) do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-endpoint-storm")
    agent_id = "fence-endpoint-storm-agent-#{System.unique_integer([:positive])}"
    scan_id = "fence-endpoint-storm-scan-#{System.unique_integer([:positive])}"

    register_endpoint_agent!(actor, agent_id, source.uid)

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      endpoint_inventory_after_pin: fn ->
        {:ok, current} = Device.get_by_uid(source.uid, false, actor: actor)
        {:ok, _} = Device.bump_identity_revision(current, actor: actor)
      end
    })

    payload = endpoint_scan_payload(agent_id, scan_id, source.uid)

    assert {:error, :identity_fence_stale} =
             EndpointInventoryIngestor.ingest_report(payload,
               actor: actor,
               upload_object: fn _key, _body, _opts -> {:error, :not_configured} end
             )

    source_uid = source.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :endpoint_inventory_ingestor, device_id: ^source_uid}}

    assert_receive {:fence, :abandoned,
                    %{pipeline: :endpoint_inventory_ingestor, device_id: ^source_uid}}

    assert endpoint_scan_device_uids(agent_id) == []
    assert endpoint_package_device_uids(agent_id) == []
  end

  defp register_endpoint_agent!(actor, agent_id, device_uid) do
    AgentRecord
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: agent_id,
        type_id: 0,
        device_uid: device_uid,
        capabilities: ["endpoint-inventory"]
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp endpoint_scan_payload(agent_id, scan_id, cached_device_uid) do
    now = DateTime.to_iso8601(DateTime.utc_now())

    %{
      "schema_version" => "serviceradar.endpoint_inventory.scan.v1",
      "agent_id" => agent_id,
      "scan_id" => scan_id,
      "device_uid" => cached_device_uid,
      "collector_version" => "endpoint-inventory-fence-test",
      "state" => "scanned",
      "coverage_state" => "complete",
      "last_scan_at" => now,
      "last_successful_scan_at" => now,
      "enabled_plugins" => ["dpkg"],
      "packages" => [
        %{
          "name" => "example-pkg",
          "version" => "1.0.0",
          "architecture" => "amd64",
          "package_manager" => "dpkg",
          "ecosystem" => "deb",
          "purl" => "pkg:deb/debian/example-pkg@1.0.0?arch=amd64"
        }
      ]
    }
  end

  defp endpoint_scan_device_uids(agent_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT device_uid FROM platform.endpoint_inventory_scans WHERE agent_id = $1",
        [agent_id]
      )

    Enum.map(rows, fn [uid] -> uid end)
  end

  defp endpoint_package_device_uids(agent_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT device_uid FROM platform.endpoint_inventory_packages WHERE agent_id = $1",
        [agent_id]
      )

    Enum.map(rows, fn [uid] -> uid end)
  end

  defp endpoint_row_count(table, device_uid) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM platform.#{table} WHERE device_uid = $1", [device_uid])

    count
  end
end
