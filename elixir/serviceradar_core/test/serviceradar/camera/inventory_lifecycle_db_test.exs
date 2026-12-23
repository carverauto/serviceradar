defmodule ServiceRadar.Camera.InventoryLifecycleDbTest do
  @moduledoc """
  Camera ingest against the camera lifecycle (OpenSpec
  `add-camera-walls-and-dashboard-catalog`, device-inventory "Camera ingest never
  revives an operator's deletion" and "Vendor snapshots retire cameras the vendor
  no longer reports"). Each payload goes through `InventoryIngestor.ingest/3`
  with its real device sync and source upsert; only device-uid resolution is
  pinned to the descriptor's own uid.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.Camera.InventoryIngestor
  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  @vendor "synthetic-nvr"
  @t0 ~U[2026-11-02 08:00:00.000000Z]

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    suffix = unique()
    assignment_id = insert_plugin_assignment!(suffix)

    %{
      assignment_id: assignment_id,
      status: %{
        agent_id: "invented-agent-#{suffix}",
        plugin_provenance: %{"assignment_id" => assignment_id}
      }
    }
  end

  test "a deleted camera its vendor still reports stays deleted, and the payload's other cameras ingest",
       ctx do
    deleted = camera!(ctx)
    soft_delete!(deleted.device_uid, "ui_delete")
    new_uid = "sr:camera-lifecycle-#{unique()}"
    new_camera = descriptor(new_uid, "cam-new-#{unique()}")

    assert :ok = ingest(ctx, [descriptor(deleted), new_camera], @t0)
    assert :ok = ingest(ctx, [descriptor(deleted)], later(@t0, 1))

    assert %{retired_reason: "device_deleted", still_reported_at: reported} = reload!(deleted)
    assert DateTime.compare(reported, later(@t0, 1)) == :eq
    assert %{deleted_at: %DateTime{}} = device!(deleted.device_uid)

    assert [
             {:active, :retired, "device_deleted", "user-invented"},
             {:retired, :retired, "still_reported", _ingestor}
           ] = events(deleted)

    assert %Source{retired_at: nil} = source_for(new_camera)
  end

  test "an operator-removed camera stays removed while its vendor reports it", ctx do
    removed = camera!(ctx)
    kept = camera!(ctx)
    assert {:ok, _} = Lifecycle.remove(removed.id, actor: system_actor())

    assert :ok = ingest(ctx, [descriptor(removed), descriptor(kept)], @t0, complete: true)
    assert :ok = ingest(ctx, [descriptor(kept)], later(@t0, 48), complete: true)

    assert :ok =
             ingest(ctx, [descriptor(removed), descriptor(kept)], later(@t0, 49), complete: true)

    assert %{retired_reason: "operator_removed", missing_since: nil} = reload!(removed)
  end

  test "a camera first reported for a deleted device is kept, retired, and its device stays deleted",
       ctx do
    uid = "sr:camera-lifecycle-#{unique()}"
    create_device!(uid)
    soft_delete!(uid, "ui_delete")
    camera = descriptor(uid, "cam-late-#{unique()}")

    assert :ok = ingest(ctx, [camera], @t0)

    assert %Source{retired_reason: "device_deleted", still_reported_at: %DateTime{}} =
             source_for(camera)

    assert %{deleted_at: %DateTime{}} = device!(uid)
  end

  test "a payload not declared complete changes no lifecycle", ctx do
    kept = camera!(ctx)
    omitted = camera!(ctx)

    assert :ok = ingest(ctx, [descriptor(kept)], @t0)
    assert :ok = ingest(ctx, [descriptor(kept)], later(@t0, 48))

    outside_details = %{
      "status" => "OK",
      "inventory_complete" => true,
      "details" => Jason.encode!(%{"camera_descriptors" => [descriptor(kept)]})
    }

    assert :ok = ingest_payload(ctx, outside_details, later(@t0, 49))

    assert %{lifecycle_state: :active} = reload!(omitted)
  end

  # A complete snapshot that names no camera is far likelier an API or parse change
  # than a fleet removed overnight; trusting it would retire every camera once the
  # grace window passed.
  test "a complete snapshot naming no camera marks none missing", ctx do
    camera = camera!(ctx)
    nameless = %{"device_uid" => camera.device_uid, "vendor" => @vendor}

    assert :ok = ingest(ctx, [], @t0, complete: true)

    assert {:refused, :missing_camera_identity, _} =
             ingest(ctx, [nameless], later(@t0, 1), complete: true)

    blank_vendor = %{descriptor(camera.device_uid, "cam-blank-#{unique()}") | "vendor" => "  "}
    blank_camera_id = descriptor(camera.device_uid, " ")

    assert {:refused, :missing_camera_identity, _} =
             ingest(ctx, [blank_vendor, blank_camera_id], later(@t0, 2), complete: true)

    assert %{lifecycle_state: :active, missing_since: nil} = reload!(camera)
    assert [] = events(camera)
  end

  test "a camera complete snapshots omit is missing, then active again when reported within the grace window",
       ctx do
    kept = camera!(ctx)
    omitted = camera!(ctx)

    assert :ok = ingest(ctx, [descriptor(kept)], @t0, complete: true)
    assert %{lifecycle_state: :missing, missing_since: missing_since} = reload!(omitted)
    assert DateTime.compare(missing_since, @t0) == :eq
    assert %{lifecycle_state: :active} = reload!(kept)

    assert :ok =
             ingest(ctx, [descriptor(kept), descriptor(omitted)], later(@t0, 1), complete: true)

    assert %{lifecycle_state: :active} = reload!(omitted)

    assert [{:active, :missing, "snapshot_omitted", _}, {:missing, :active, "reported_again", _}] =
             events(omitted)
  end

  test "a camera missing past the grace window retires as vendor_removed and returns when reported",
       ctx do
    kept = camera!(ctx)
    omitted = camera!(ctx)

    assert :ok = ingest(ctx, [descriptor(kept)], @t0, complete: true)
    assert :ok = ingest(ctx, [descriptor(kept)], later(@t0, 23), complete: true)
    assert %{lifecycle_state: :missing} = reload!(omitted)

    assert :ok = ingest(ctx, [descriptor(kept)], later(@t0, 25), complete: true)
    assert %{lifecycle_state: :retired, retired_reason: "vendor_removed"} = reload!(omitted)

    assert :ok = ingest(ctx, [descriptor(kept), descriptor(omitted)], later(@t0, 26))
    assert %{lifecycle_state: :active, retired_reason: nil} = reload!(omitted)

    assert [
             {:active, :missing, "snapshot_omitted", _},
             {:missing, :retired, "vendor_removed", _},
             {:retired, :active, "reported_again", _}
           ] = events(omitted)
  end

  test "the PTZ capability is stored, survives a run without a usable report, and clears when reported fixed",
       ctx do
    camera = descriptor(camera!(ctx))
    stored = %{"pan_tilt" => false, "zoom" => false, "presets" => true}

    for {fields, hours, expected} <- [
          {%{}, 0, nil},
          {%{"ptz" => stored}, 1, stored},
          {%{"ptz" => %{"zoom" => false}}, 2, stored},
          {%{}, 3, stored},
          {%{"ptz" => "PTZ", "name" => "Renamed camera"}, 4, stored},
          {%{"ptz" => %{"pan_tilt" => false, "zoom" => false, "presets" => false}}, 5, nil}
        ] do
      reported = Map.merge(camera, fields)
      assert :ok = ingest(ctx, [reported], later(@t0, hours))

      assert %Source{ptz_capabilities: ^expected, display_name: name} = source_for(camera)
      assert name == reported["name"]
    end
  end

  test "the sensor kind is stored and survives an older plugin and an unknown value", ctx do
    camera = descriptor(camera!(ctx))

    for {fields, hours, expected} <- [
          {%{}, 0, nil},
          {%{"sensor_kind" => "radar"}, 1, :radar},
          {%{}, 2, :radar},
          {%{"sensor_kind" => "lidar"}, 3, :radar},
          {%{"sensor_kind" => "camera"}, 4, :camera}
        ] do
      name = "Yard sensor #{hours}"
      reported = camera |> Map.merge(fields) |> Map.put("name", name)
      assert :ok = ingest(ctx, [reported], later(@t0, hours))

      assert %Source{sensor_kind: ^expected, display_name: ^name} = source_for(camera)
    end
  end

  test "saved detection zones survive the next inventory run, and cleared ones stay cleared",
       ctx do
    source = camera!(ctx)

    reported =
      source
      |> descriptor()
      |> Map.put("metadata", %{"detection_roi_grid" => %{"focus" => [9], "ignore" => []}})

    for {zones, hours} <- [
          {%{"focus" => [1, 2], "ignore" => [7]}, 0},
          {%{"focus" => [], "ignore" => []}, 1}
        ] do
      saved = Map.put(source_for(reported).metadata, "detection_roi_grid", zones)
      Source.update_source!(source_for(reported), %{metadata: saved}, actor: system_actor())

      name = "Gate camera #{hours}"
      assert :ok = ingest(ctx, [Map.put(reported, "name", name)], later(@t0, hours))

      assert %Source{display_name: ^name, metadata: %{"detection_roi_grid" => ^zones}} =
               source_for(reported)
    end
  end

  defp camera!(ctx) do
    uid = "sr:camera-lifecycle-#{unique()}"
    create_device!(uid)
    create_source!(uid, %{vendor: @vendor, discovery_assignment_id: ctx.assignment_id})
  end

  defp descriptor(%Source{device_uid: uid, vendor_camera_id: camera_id}),
    do: descriptor(uid, camera_id)

  defp descriptor(uid, camera_id) do
    %{"device_uid" => uid, "vendor" => @vendor, "camera_id" => camera_id, "name" => "Gate camera"}
  end

  # The plugin result envelope: descriptors and the completeness declaration sit
  # in the JSON-encoded `details`.
  defp ingest(ctx, descriptors, observed_at, opts \\ []) do
    details =
      if opts[:complete],
        do: %{"camera_descriptors" => descriptors, "inventory_complete" => true},
        else: %{"camera_descriptors" => descriptors}

    ingest_payload(ctx, %{"status" => "OK", "details" => Jason.encode!(details)}, observed_at)
  end

  defp ingest_payload(ctx, payload, observed_at) do
    InventoryIngestor.ingest(payload, ctx.status,
      actor: system_actor(),
      observed_at: observed_at,
      resolve_device_uid: fn _descriptor, _status, _actor -> {:ok, nil} end
    )
  end

  defp source_for(%{"camera_id" => camera_id}) do
    Source
    |> Ash.Query.filter(vendor == @vendor and vendor_camera_id == ^camera_id)
    |> Ash.read_one!(actor: system_actor())
  end

  defp later(time, hours), do: DateTime.shift(time, hour: hours)
end
