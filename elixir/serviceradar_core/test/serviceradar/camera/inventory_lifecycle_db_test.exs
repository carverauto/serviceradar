defmodule ServiceRadar.Camera.InventoryLifecycleDbTest do
  @moduledoc """
  Database tests for `InventoryIngestor.ingest/3` covering camera lifecycle
  (OpenSpec `add-camera-walls-and-dashboard-catalog`, device-inventory "Camera
  ingest never revives an operator's deletion" and "Vendor snapshots retire
  cameras the vendor no longer reports") and hostname non-identity,
  `camera_hostname` review decisions, and atomic create/IP-claim rollback
  (OpenSpec `stop-name-as-identity-evidence`, D9). Lifecycle payloads pin
  device-uid resolution to the descriptor's own uid; identity and review tests
  exercise default resolution or explicit test hooks.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.Camera.InventoryIngestor
  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DistinctDeviceAssertion
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.IdentityReconciler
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

  test "a camera descriptor matched only by hostname stays separate and records one review decision",
       ctx do
    suffix = unique()
    hostname = "cam-single-#{suffix}.example.com"
    ip = "192.0.2.#{rem(suffix, 200) + 10}"

    existing =
      create_device_with!(%{
        uid: "sr:existing-host-#{suffix}",
        hostname: hostname,
        type: "camera",
        type_id: 7
      })

    descriptor = %{
      "vendor" => @vendor,
      "camera_id" => "cam-hint-#{suffix}",
      "name" => "Hint Camera",
      "ip" => ip,
      "metadata" => %{"camera_host" => hostname}
    }

    assert :ok = ingest_default(ctx, [descriptor], @t0)

    source = source_for(descriptor)
    assert source.device_uid != existing.uid

    assert [
             %IdentityDecision{
               decision_kind: :policy_block,
               reason: "hostname_agreement_not_identity",
               source: "camera_hostname",
               subject: ^ip,
               device_uids: device_uids,
               evidence: evidence
             }
           ] = hostname_review_decisions(source.device_uid)

    assert device_uids == Enum.sort([source.device_uid, existing.uid])

    assert evidence == %{
             "name" => hostname,
             "ip" => ip,
             "incoming_device_uid" => source.device_uid,
             "existing_device_uid" => existing.uid
           }
  end

  test "a descriptor with only a hostname hint stays unresolved in resolve_identity_from_hints",
       ctx do
    suffix = unique()
    hostname = "cam-only-host-#{suffix}.example.com"
    parent = self()

    _existing =
      create_device_with!(%{
        uid: "sr:existing-only-host-#{suffix}",
        hostname: hostname,
        type: "camera",
        type_id: 7
      })

    descriptor = %{"metadata" => %{"camera_host" => hostname}}

    payload = %{
      "status" => "OK",
      "details" => Jason.encode!(%{"camera_descriptors" => [descriptor]})
    }

    assert {:refused, :missing_camera_identity, _} =
             InventoryIngestor.ingest(payload, ctx.status,
               actor: system_actor(),
               observed_at: @t0,
               device_sync: fn resolved, _status, _observed_at, _actor ->
                 send(parent, {:synced_uid, resolved["device_uid"]})
                 :ok
               end
             )

    assert_receive {:synced_uid, nil}
  end

  test "fallback_generated_camera_uid does not attach to a device matched only by hostname",
       ctx do
    suffix = unique()
    hostname = "cam-fallback-#{suffix}.example.com"
    ip = "198.51.100.#{rem(suffix, 200) + 10}"
    parent = self()

    agent_device =
      create_device_with!(%{
        uid: "sr:agent-fallback-#{suffix}",
        agent_id: "agent-fallback-#{suffix}",
        hostname: "agent-#{suffix}.example.com",
        ip: ip,
        discovery_sources: ["agent"]
      })

    same_name =
      create_device_with!(%{
        uid: "sr:same-name-fallback-#{suffix}",
        hostname: hostname,
        type: "camera",
        type_id: 7
      })

    descriptor = %{
      "device_uid" => agent_device.uid,
      "ip" => ip,
      "metadata" => %{"camera_host" => hostname}
    }

    payload = %{
      "status" => "OK",
      "details" => Jason.encode!(%{"camera_descriptors" => [descriptor]})
    }

    assert {:refused, :missing_camera_identity, _} =
             InventoryIngestor.ingest(payload, ctx.status,
               actor: system_actor(),
               observed_at: @t0,
               resolve_device_uid: fn d, _status, _actor -> d["device_uid"] end,
               device_sync: fn resolved, _status, _observed_at, _actor ->
                 send(parent, {:fallback_uid, resolved["device_uid"]})
                 :ok
               end
             )

    assert_receive {:fallback_uid, resolved_uid}
    assert is_binary(resolved_uid)
    assert resolved_uid != same_name.uid
  end

  test "no hostname review is recorded when multiple live devices or only another partition share the hostname",
       ctx do
    suffix = unique()
    dup_hostname = "cam-dup-#{suffix}.example.com"
    other_part_hostname = "cam-other-part-#{suffix}.example.com"

    for i <- 1..2 do
      create_device_with!(%{
        uid: "sr:dup-host-#{suffix}-#{i}",
        hostname: dup_hostname,
        type: "camera",
        type_id: 7
      })
    end

    create_device_with!(%{
      uid: "sr:other-part-#{suffix}",
      hostname: other_part_hostname,
      partition: "other-#{suffix}",
      type: "camera",
      type_id: 7
    })

    dup_desc = %{
      "vendor" => @vendor,
      "camera_id" => "cam-dup-#{suffix}",
      "metadata" => %{"camera_host" => dup_hostname}
    }

    other_part_desc = %{
      "vendor" => @vendor,
      "camera_id" => "cam-other-part-#{suffix}",
      "metadata" => %{"camera_host" => other_part_hostname}
    }

    assert :ok = ingest_default(ctx, [dup_desc, other_part_desc], @t0)

    assert [] = hostname_review_decisions(source_for(dup_desc).device_uid)
    assert [] = hostname_review_decisions(source_for(other_part_desc).device_uid)
  end

  test "review runs after the address claim and uses the descriptor's own hostname, not a MAC peer's",
       ctx do
    suffix = unique()
    claimed_hostname = "cam-claimed-#{suffix}.example.com"
    claimed_ip = "192.0.2.#{rem(suffix, 100) + 10}"

    holder =
      create_device_with!(%{
        uid: "sweep-claimable-#{suffix}",
        hostname: claimed_hostname,
        ip: claimed_ip,
        metadata: %{"identity_state" => "provisional"}
      })

    claimed_desc = %{
      "vendor" => @vendor,
      "camera_id" => "cam-claimed-#{suffix}",
      "ip" => claimed_ip,
      "metadata" => %{"camera_host" => claimed_hostname}
    }

    assert :ok = ingest_default(ctx, [claimed_desc], @t0)
    claimed_source = source_for(claimed_desc)
    assert %Device{deleted_at: %DateTime{}} = device!(holder.uid)
    assert %Device{ip: ^claimed_ip} = device!(claimed_source.device_uid)
    assert [] = hostname_review_decisions(claimed_source.device_uid)

    peer_mac =
      "00:00:5e:00:53:#{suffix |> rem(200) |> Integer.to_string(16) |> String.pad_leading(2, "0")}"

    peer_hostname = "cam-peer-#{suffix}.example.com"

    _peer =
      create_device_with!(%{
        uid: "sr:mac-peer-#{suffix}",
        hostname: peer_hostname,
        mac: peer_mac
      })

    no_host_uid = "sr:no-own-host-#{suffix}"

    no_host_desc = %{
      "device_uid" => no_host_uid,
      "vendor" => @vendor,
      "camera_id" => "cam-no-host-#{suffix}",
      "identity" => %{"mac" => peer_mac},
      "metadata" => %{}
    }

    assert :ok = ingest(ctx, [no_host_desc], @t0)
    assert %Device{hostname: ^peer_hostname} = device!(no_host_uid)
    assert [] = hostname_review_decisions(no_host_uid)
  end

  test "camera create and address claim are atomic when the claim merge is blocked", ctx do
    suffix = unique()
    ip = "198.51.100.#{rem(suffix, 100) + 10}"
    camera_uid = "sr:atomic-cam-#{suffix}"

    holder =
      create_device_with!(%{
        uid: "sweep-atomic-#{suffix}",
        hostname: "cam-atomic-#{suffix}.example.com",
        ip: ip,
        metadata: %{"identity_state" => "provisional"}
      })

    DistinctDeviceAssertion
    |> Ash.Changeset.for_create(:assert, %{device_a: holder.uid, device_b: camera_uid},
      actor: system_actor()
    )
    |> Ash.create!()

    descriptor = %{
      "device_uid" => camera_uid,
      "vendor" => @vendor,
      "camera_id" => "cam-atomic-#{suffix}",
      "ip" => ip,
      "metadata" => %{"camera_host" => "cam-atomic-#{suffix}.example.com"}
    }

    assert {:error, {:camera_inventory_sync_failed, [_failure]}} = ingest(ctx, [descriptor], @t0)

    assert match?({:error, _}, Device.get_by_uid(camera_uid, true, actor: system_actor()))
    assert %Device{deleted_at: nil, ip: ^ip} = device!(holder.uid)
    assert [] = hostname_review_decisions(camera_uid)
  end

  test "a camera matched by a strong MAC identifier resolves to that device without a hostname review",
       ctx do
    suffix = unique()
    shared_hostname = "cam-strong-#{suffix}.example.com"

    mac =
      "00:00:5e:00:53:#{suffix |> rem(200) |> Integer.to_string(16) |> String.pad_leading(2, "0")}"

    existing_cam =
      create_device_with!(%{
        uid: "sr:strong-cam-#{suffix}",
        mac: mac,
        hostname: "other-name-#{suffix}.example.com",
        type: "camera",
        type_id: 7
      })

    :ok =
      IdentityReconciler.register_identifiers(
        existing_cam.uid,
        IdentityReconciler.extract_strong_identifiers(%{mac: mac}),
        actor: system_actor()
      )

    _same_name =
      create_device_with!(%{
        uid: "sr:same-name-strong-#{suffix}",
        hostname: shared_hostname,
        type: "camera",
        type_id: 7
      })

    descriptor = %{
      "vendor" => @vendor,
      "camera_id" => "cam-strong-#{suffix}",
      "identity" => %{"mac" => mac},
      "metadata" => %{"camera_host" => shared_hostname}
    }

    assert :ok = ingest_default(ctx, [descriptor], @t0)
    assert source_for(descriptor).device_uid == existing_cam.uid
    assert [] = hostname_review_decisions(existing_cam.uid)
  end

  test "a bare IPv6 camera id is not read as the MAC its hex digits spell", ctx do
    suffix = unique()
    ipv6_id = "2001:db8:abcd::1"
    spelled_mac = "20:01:DB:8A:BC:D1"

    existing =
      create_device_with!(%{
        uid: "sr:spelled-mac-#{suffix}",
        mac: spelled_mac,
        type: "camera",
        type_id: 7
      })

    :ok =
      IdentityReconciler.register_identifiers(
        existing.uid,
        IdentityReconciler.extract_strong_identifiers(%{mac: spelled_mac}),
        actor: system_actor()
      )

    payload = %{
      "metadata" => %{"plugin" => "axis-camera"},
      "camera_host" => ipv6_id,
      "device_info" => %{"ProdType" => "Network Camera"},
      "streams" => [%{"id" => "main", "url" => "rtsp://192.0.2.45/axis-media/media.amp"}]
    }

    opts = [actor: system_actor(), observed_at: @t0]
    assert :ok = InventoryIngestor.ingest(payload, ctx.status, opts)

    source =
      Source
      |> Ash.Query.filter(vendor == "axis" and vendor_camera_id == ^ipv6_id)
      |> Ash.read_one!(actor: system_actor())

    assert %Source{device_uid: device_uid} = source
    assert is_binary(device_uid) and device_uid != ""
    refute device_uid == existing.uid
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

  defp ingest_default(ctx, descriptors, observed_at) do
    payload = %{
      "status" => "OK",
      "details" => Jason.encode!(%{"camera_descriptors" => descriptors})
    }

    InventoryIngestor.ingest(payload, ctx.status, actor: system_actor(), observed_at: observed_at)
  end

  defp create_device_with!(attrs) do
    Device
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  defp hostname_review_decisions(device_uid) do
    {:ok, decisions} = IdentityDecision.for_device(device_uid, actor: system_actor())

    Enum.filter(decisions, fn decision ->
      decision.decision_kind == :policy_block and
        decision.reason == "hostname_agreement_not_identity"
    end)
  end

  defp source_for(%{"camera_id" => camera_id}) do
    Source
    |> Ash.Query.filter(vendor == @vendor and vendor_camera_id == ^camera_id)
    |> Ash.read_one!(actor: system_actor())
  end

  defp later(time, hours), do: DateTime.shift(time, hour: hours)
end
