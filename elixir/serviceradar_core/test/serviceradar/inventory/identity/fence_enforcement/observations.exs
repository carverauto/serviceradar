defmodule ServiceRadar.Inventory.Identity.FenceEnforcementTest.Observations do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Fixtures

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DeviceSourceObservationIngestor
  alias ServiceRadar.Repo

  def merge_to_survivor(ctx) do
    %{actor: actor} = ctx
    source = seed!(ctx, "dso-fence-source")
    survivor = seed!(ctx, "dso-fence-survivor")
    steady = seed!(ctx, "dso-fence-steady")
    source_instance = unique_source_instance("dso-merge")
    on_exit(fn -> cleanup_source_snapshot!(source_instance) end)

    snapshot1 = dso_snapshot(source_instance, "dso-col-1", "a", "2026-07-13T18:00:00.000000Z")

    assert :ok =
             DeviceSourceObservationIngestor.activate_resolved(snapshot1, [
               dso_observation(snapshot1, source.uid, "obj-source", source.integration_id),
               dso_observation(snapshot1, steady.uid, "obj-steady", steady.integration_id)
             ])

    snapshot2 = dso_snapshot(source_instance, "dso-col-2", "b", "2026-07-13T18:05:00.000000Z")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      device_source_observation_after_pin:
        once_fun(fn -> merge!(source.uid, survivor.uid, actor) end)
    })

    assert :ok =
             DeviceSourceObservationIngestor.activate_resolved(snapshot2, [
               dso_observation(snapshot2, source.uid, "obj-source", source.integration_id),
               dso_observation(snapshot2, steady.uid, "obj-steady", steady.integration_id)
             ])

    source_uid = source.uid
    steady_uid = steady.uid
    survivor_uid = survivor.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :device_source_observation_ingestor, device_id: ^source_uid}}

    refute_received {:fence, :abandoned, %{device_id: ^source_uid}}
    refute_received {:fence, :stale, %{device_id: ^steady_uid}}

    assert %Device{deleted_reason: "merged"} = device!(source.uid, actor)

    rows = dso_rows(source_instance)
    assert length(rows) == 2

    by_obj = Map.new(rows, fn row -> {row.source_object_id, row} end)

    assert %{device_id: ^survivor_uid, present: true, collection_id: "dso-col-2"} =
             by_obj["obj-source"]

    assert %{device_id: ^steady_uid, present: true, collection_id: "dso-col-2"} =
             by_obj["obj-steady"]

    assert %{collection_id: "dso-col-2", device_count: 2, absent_count: 0} =
             dso_snapshot_row(source_instance)
  end

  def repeated_transition(ctx) do
    %{actor: actor} = ctx
    device = seed!(ctx, "dso-fence-storm")
    source_instance = unique_source_instance("dso-storm")
    on_exit(fn -> cleanup_source_snapshot!(source_instance) end)

    snapshot = dso_snapshot(source_instance, "dso-storm-1", "c", "2026-07-13T18:10:00.000000Z")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      device_source_observation_after_pin: fn ->
        {:ok, current} = Device.get_by_uid(device.uid, false, actor: actor)
        {:ok, _} = Device.bump_identity_revision(current, actor: actor)
      end
    })

    assert {:error, :identity_fence_stale} =
             DeviceSourceObservationIngestor.activate_resolved(snapshot, [
               dso_observation(snapshot, device.uid, "obj-storm", device.integration_id)
             ])

    uid = device.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :device_source_observation_ingestor, device_id: ^uid}}

    assert_receive {:fence, :stale,
                    %{pipeline: :device_source_observation_ingestor, device_id: ^uid}}

    assert_receive {:fence, :abandoned,
                    %{pipeline: :device_source_observation_ingestor, device_id: ^uid}}

    assert dso_rows(source_instance) == []
    assert dso_snapshot_row(source_instance) == nil
  end

  def retained_identity(ctx) do
    %{actor: actor} = ctx
    device = seed!(ctx, "dso-fence-retained")
    {:ok, live} = Device.get_by_uid(device.uid, false, actor: actor)
    {:ok, _} = Device.soft_delete(live, "ui_delete", "fence-test", actor: actor)

    source_instance = unique_source_instance("dso-retained")
    on_exit(fn -> cleanup_source_snapshot!(source_instance) end)

    snapshot =
      dso_snapshot(source_instance, "dso-retained-1", "d", "2026-07-13T18:15:00.000000Z")

    assert :ok =
             DeviceSourceObservationIngestor.activate_resolved(snapshot, [
               dso_observation(snapshot, device.uid, "obj-retained", device.integration_id)
             ])

    uid = device.uid

    assert_receive {:fence, :retained,
                    %{pipeline: :device_source_observation_ingestor, device_id: ^uid}}

    assert %Device{deleted_at: %DateTime{}, deleted_reason: "ui_delete"} = device!(uid, actor)
    assert dso_rows(source_instance) == []
    assert %{collection_id: "dso-retained-1", device_count: 0} = dso_snapshot_row(source_instance)
  end

  def activate_live(ctx) do
    device = seed!(ctx, "dso-fence-live")
    source_instance_resolved = unique_source_instance("dso-live-resolved")
    source_instance_ingest = unique_source_instance("dso-live-ingest")

    on_exit(fn ->
      cleanup_source_snapshot!(source_instance_resolved)
      cleanup_source_snapshot!(source_instance_ingest)
    end)

    snapshot =
      dso_snapshot(source_instance_resolved, "dso-live-1", "e", "2026-07-13T18:20:00.000000Z")

    assert :ok =
             DeviceSourceObservationIngestor.activate_resolved(snapshot, [
               dso_observation(snapshot, device.uid, "obj-live-1", device.integration_id)
             ])

    uid = device.uid
    refute_received {:fence, :stale, %{device_id: ^uid}}
    refute_received {:fence, :abandoned, %{device_id: ^uid}}
    refute_received {:fence, :retained, %{device_id: ^uid}}

    assert [%{device_id: ^uid, present: true, collection_id: "dso-live-1"}] =
             dso_rows(source_instance_resolved)

    integration_id = "example-inventory:v1:#{source_instance_ingest}:device:202"

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: uid,
        identifier_type: :integration_id,
        identifier_value: integration_id,
        partition: "default",
        source: "example-inventory"
      })
      |> Ash.create(actor: ctx.actor)

    envelope = %{
      "schema" => "serviceradar.device_discovery.v1",
      "source" => "example-inventory",
      "collection_id" => "dso-live-ingest-1",
      "reference_hash" => String.duplicate("f", 64),
      "observed_at" => "2026-07-13T18:25:00.000000Z",
      "metadata" => %{
        "source_instance" => source_instance_ingest,
        "snapshot_complete" => true,
        "query_hash" => String.duplicate("1", 64)
      }
    }

    update = %{
      "partition" => "default",
      "source" => "example-inventory",
      "device_id" => "202",
      "hostname" => "live-edge-01.example.com",
      "ip" => device.ip,
      "metadata" => %{
        "integration_id" => integration_id,
        "source_metadata" => %{"instance_id" => source_instance_ingest}
      }
    }

    assert :ok =
             DeviceSourceObservationIngestor.ingest(envelope, [update], %{partition: "default"})

    refute_received {:fence, :stale, %{device_id: ^uid}}
    refute_received {:fence, :abandoned, %{device_id: ^uid}}
    refute_received {:fence, :retained, %{device_id: ^uid}}

    assert [%{device_id: ^uid, present: true, collection_id: "dso-live-ingest-1"}] =
             dso_rows(source_instance_ingest)
  end

  def unique_source_instance(prefix),
    do: "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"

  def dso_snapshot(
        source_instance,
        collection_id,
        hash_char,
        observed_at_iso,
        source \\ "example-inventory"
      ) do
    {:ok, observed_at, _} = DateTime.from_iso8601(observed_at_iso)

    %{
      partition: "default",
      source: source,
      source_instance: source_instance,
      collection_id: collection_id,
      content_hash: String.duplicate(hash_char, 64),
      query_hash: String.duplicate("0", 64),
      observed_at: observed_at,
      metadata: %{}
    }
  end

  def dso_observation(snapshot, device_id, source_object_id, source_integration_id) do
    %{
      device_id: device_id,
      partition: snapshot.partition,
      source: snapshot.source,
      source_instance: snapshot.source_instance,
      source_object_id: source_object_id,
      source_integration_id: source_integration_id,
      collection_id: snapshot.collection_id,
      content_hash: snapshot.content_hash,
      query_hash: snapshot.query_hash,
      present: true,
      first_observed_at: snapshot.observed_at,
      last_observed_at: snapshot.observed_at,
      absent_since: nil,
      hostname: "#{source_object_id}.example.com",
      ip: unique_ip(),
      mac: nil,
      serial_number: nil,
      vendor_name: "Example",
      model: "Switch",
      device_type: "Switch",
      site_name: nil,
      management_status: "Managed",
      metadata: %{}
    }
  end

  def dso_rows(source_instance, source \\ "example-inventory") do
    %{rows: rows} =
      Repo.query!(
        "SELECT device_id, source_object_id, collection_id, present FROM platform.device_source_observations WHERE source = $1 AND source_instance = $2 ORDER BY source_object_id",
        [source, source_instance]
      )

    Enum.map(rows, fn [device_id, source_object_id, collection_id, present] ->
      %{
        device_id: device_id,
        source_object_id: source_object_id,
        collection_id: collection_id,
        present: present
      }
    end)
  end

  def dso_snapshot_row(source_instance) do
    case Repo.query!(
           "SELECT collection_id, device_count, absent_count FROM platform.device_source_snapshots WHERE source = $1 AND source_instance = $2",
           ["example-inventory", source_instance]
         ) do
      %{rows: []} ->
        nil

      %{rows: [[collection_id, device_count, absent_count]]} ->
        %{
          collection_id: collection_id,
          device_count: device_count,
          absent_count: absent_count
        }
    end
  end

  def cleanup_source_snapshot!(source_instance, source \\ "example-inventory") do
    Repo.query!(
      "DELETE FROM platform.device_source_observations WHERE source = $1 AND source_instance = $2",
      [source, source_instance]
    )

    Repo.query!(
      "DELETE FROM platform.device_source_snapshots WHERE source = $1 AND source_instance = $2",
      [source, source_instance]
    )
  end
end
