defmodule ServiceRadar.Camera.InventoryIngestorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.InventoryIngestor

  describe "merge_local_relay_metadata/2" do
    test "preserves local relay metadata when incoming plugin metadata omits it" do
      assert %{"source" => "protect-bootstrap", "insecure_skip_verify" => true} =
               InventoryIngestor.merge_local_relay_metadata(
                 %{"insecure_skip_verify" => true},
                 %{"source" => "protect-bootstrap"}
               )
    end

    test "keeps incoming relay metadata when the plugin provides it" do
      assert %{"insecure_skip_verify" => false} =
               InventoryIngestor.merge_local_relay_metadata(
                 %{"insecure_skip_verify" => true},
                 %{"insecure_skip_verify" => false}
               )
    end
  end

  test "a camera source keeps its saved detection zones, even cleared ones, over the plugin's metadata" do
    reported = %{"focus" => [9], "ignore" => []}

    for saved <- [%{"focus" => [1, 2], "ignore" => [7]}, %{"focus" => [], "ignore" => []}],
        incoming <- [
          %{"site" => "SITE01"},
          %{"site" => "SITE01", "detection_roi_grid" => reported}
        ] do
      assert InventoryIngestor.merge_local_source_metadata(
               %{"detection_roi_grid" => saved, "site" => "SITE00"},
               incoming
             ) == %{"detection_roi_grid" => saved, "site" => "SITE01"}
    end
  end

  test "a camera source whose stored metadata cannot be read is not upserted with the plugin's" do
    attrs = %{vendor: "axis", metadata: %{"detection_roi_grid" => %{"focus" => [9]}}}

    assert {:error, :invented_read_failure} =
             InventoryIngestor.preserve_source_metadata(attrs, {:error, :invented_read_failure})

    saved = %{"focus" => [1], "ignore" => []}

    assert {:ok, %{metadata: %{"detection_roi_grid" => ^saved}}} =
             InventoryIngestor.preserve_source_metadata(
               attrs,
               {:ok, %{metadata: %{"detection_roi_grid" => saved}}}
             )

    assert {:ok, %{metadata: %{"detection_roi_grid" => %{"focus" => [9]}}}} =
             InventoryIngestor.preserve_source_metadata(attrs, {:ok, nil})
  end

  test "upserts normalized sources and profiles from plugin camera descriptors" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    payload = %{
      "camera_descriptors" => [
        %{
          "device_uid" => "device-1",
          "vendor" => "axis",
          "camera_id" => "cam-1",
          "name" => "Front Door",
          "source_url" => "rtsp://camera.local/front",
          "stream_profiles" => [
            %{
              "name" => "main",
              "profile_id" => "main-1",
              "rtsp_transport" => "tcp",
              "codec" => "h264"
            }
          ]
        }
      ]
    }

    status = %{agent_id: "agent-1", gateway_id: "gateway-1"}

    assert :ok =
             InventoryIngestor.ingest(payload, status,
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.device_uid == "device-1"
    assert source_attrs.vendor == "axis"
    assert source_attrs.vendor_camera_id == "cam-1"
    assert source_attrs.assigned_agent_id == "agent-1"
    assert source_attrs.assigned_gateway_id == "gateway-1"

    assert_receive {:profile_upsert, profile_attrs}
    assert profile_attrs.profile_name == "main"
    assert profile_attrs.vendor_profile_id == "main-1"
    assert profile_attrs.rtsp_transport == "tcp"
    assert profile_attrs.codec_hint == "h264"
  end

  test "creates a default profile when descriptors omit explicit stream profiles" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    payload = %{
      "cameras" => [
        %{
          "device_uid" => "device-2",
          "vendor" => "protect",
          "camera_id" => "cam-2",
          "source_url" => "rtsp://camera.local/protect",
          "codec_hint" => "h264"
        }
      ]
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{},
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:source_upsert, _}
    assert_receive {:profile_upsert, profile_attrs}
    assert profile_attrs.profile_name == "default"
    assert profile_attrs.codec_hint == "h264"
  end

  test "ingests camera descriptors embedded in plugin details JSON" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    payload = %{
      "status" => "OK",
      "details" =>
        Jason.encode!(%{
          "camera_descriptors" => [
            %{
              "device_uid" => "device-embedded-1",
              "vendor" => "axis",
              "camera_id" => "cam-embedded-1",
              "display_name" => "Embedded Camera",
              "stream_profiles" => [
                %{
                  "profile_name" => "main",
                  "source_url_override" => "rtsp://camera.local/embedded-main",
                  "codec_hint" => "h264"
                }
              ]
            }
          ]
        })
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{},
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.device_uid == "device-embedded-1"
    assert source_attrs.vendor_camera_id == "cam-embedded-1"

    assert_receive {:profile_upsert, profile_attrs}
    assert profile_attrs.profile_name == "main"
    assert profile_attrs.source_origin == "rtsp://camera.local"
    assert profile_attrs.codec_hint == "h264"
  end

  test "derives axis camera descriptors from legacy plugin details JSON" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    payload = %{
      "status" => "OK",
      "details" =>
        Jason.encode!(%{
          "camera_host" => "10.0.0.50",
          "device_info" => %{
            "SerialNumber" => "axis-serial-1",
            "ProdFullName" => "AXIS P1465-LE",
            "root.Network.eth0.MACAddress" => "02:00:5E:10:00:50"
          },
          "streams" => [
            %{
              "id" => "main",
              "protocol" => "rtsp",
              "url" => "rtsp://10.0.0.50/axis-media/media.amp?videocodec=h264"
            }
          ],
          "metadata" => %{"plugin" => "axis-camera"}
        })
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{},
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.device_uid == "axis-serial-1"
    assert source_attrs.vendor == "axis"
    assert source_attrs.vendor_camera_id == "axis-serial-1"
    assert source_attrs.display_name == "AXIS P1465-LE"

    assert_receive {:profile_upsert, profile_attrs}
    assert profile_attrs.profile_name == "main"
    assert profile_attrs.source_origin == "rtsp://10.0.0.50"
    assert profile_attrs.rtsp_transport == "tcp"
    assert profile_attrs.codec_hint == "h264"
  end

  test "derives camera descriptors from generic device enrichment and resolves canonical device uid" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    resolve_device_uid = fn descriptor, status, _actor ->
      send(parent, {:resolve_device_uid, descriptor, status})
      "device-canonical-42"
    end

    payload = %{
      "status" => "OK",
      "details" =>
        Jason.encode!(%{
          "camera_host" => "10.0.0.50",
          "device_enrichment" => %{
            "identity" => %{
              "serial" => "axis-serial-42",
              "mac" => "AA:BB:CC:DD:EE:FF"
            },
            "camera" => %{
              "vendor" => "AXIS",
              "model" => "P1465-LE"
            },
            "streams" => [
              %{
                "id" => "main",
                "protocol" => "rtsp",
                "url" => "rtsp://10.0.0.50/axis-media/media.amp?videocodec=h264",
                "auth_mode" => "digest",
                "credential_reference_id" => "secretref:password:axis-42"
              }
            ],
            "source" => %{
              "plugin_id" => "axis-camera",
              "camera_host" => "10.0.0.50"
            }
          }
        })
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{agent_id: "agent-42", gateway_id: "gateway-42"},
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: resolve_device_uid,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:resolve_device_uid, descriptor, status}
    assert descriptor["vendor"] == "axis"
    assert descriptor["camera_id"] == "axis-serial-42"
    assert status.agent_id == "agent-42"

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.device_uid == "device-canonical-42"
    assert source_attrs.vendor == "axis"
    assert source_attrs.vendor_camera_id == "axis-serial-42"
    assert source_attrs.assigned_agent_id == "agent-42"
    assert source_attrs.assigned_gateway_id == "gateway-42"

    assert_receive {:profile_upsert, profile_attrs}
    assert profile_attrs.profile_name == "main"
    assert profile_attrs.source_origin == "rtsp://10.0.0.50"
    assert profile_attrs.rtsp_transport == "tcp"
    assert profile_attrs.codec_hint == "h264"
    assert profile_attrs.metadata["auth_mode"] == "digest"
    assert profile_attrs.metadata["credential_reference_id"] == "secretref:password:axis-42"
    assert profile_attrs.metadata["protocol"] == "rtsp"
  end

  test "replaces explicit vendor device uid when identity resolution returns a canonical uid" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    resolve_device_uid = fn descriptor, status, _actor ->
      send(parent, {:resolve_device_uid, descriptor, status})
      "sr:camera-canonical-1"
    end

    device_sync = fn descriptor, status, observed_at, _actor ->
      send(parent, {:device_sync, descriptor, status, observed_at})
      :ok
    end

    observed_at = ~U[2026-03-25 20:00:00Z]

    payload = %{
      "camera_descriptors" => [
        %{
          "device_uid" => "aa:bb:cc:dd:ee:ff",
          "vendor" => "ubiquiti",
          "camera_id" => "protect-camera-1",
          "display_name" => "Front Door",
          "ip" => "192.168.1.90",
          "identity" => %{"mac" => "aa:bb:cc:dd:ee:ff"},
          "metadata" => %{"camera_host" => "192.168.1.90"},
          "stream_profiles" => [%{"profile_name" => "High", "codec_hint" => "h264"}]
        }
      ]
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{gateway_id: "gateway-1"},
               observed_at: observed_at,
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: resolve_device_uid,
               device_sync: device_sync
             )

    assert_receive {:resolve_device_uid, descriptor, status}
    assert descriptor["device_uid"] == "aa:bb:cc:dd:ee:ff"
    assert status.gateway_id == "gateway-1"

    assert_receive {:device_sync, synced_descriptor, _status, ^observed_at}
    assert synced_descriptor["device_uid"] == "sr:camera-canonical-1"

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.device_uid == "sr:camera-canonical-1"

    assert_receive {:profile_upsert, profile_attrs}
    assert profile_attrs.profile_name == "High"
  end

  test "replaces explicit camera id placeholders when identity resolution returns a canonical uid" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    resolve_device_uid = fn descriptor, _status, _actor ->
      send(parent, {:resolve_device_uid, descriptor})
      "sr:camera-canonical-2"
    end

    device_sync = fn descriptor, _status, _observed_at, _actor ->
      send(parent, {:device_sync, descriptor})
      :ok
    end

    payload = %{
      "camera_descriptors" => [
        %{
          "device_uid" => "protect-camera-2",
          "vendor" => "ubiquiti",
          "camera_id" => "protect-camera-2",
          "display_name" => "Garage Door",
          "stream_profiles" => [%{"profile_name" => "High"}]
        }
      ]
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{},
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: resolve_device_uid,
               device_sync: device_sync
             )

    assert_receive {:resolve_device_uid, descriptor}
    assert descriptor["device_uid"] == "protect-camera-2"

    assert_receive {:device_sync, synced_descriptor}
    assert synced_descriptor["device_uid"] == "sr:camera-canonical-2"

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.device_uid == "sr:camera-canonical-2"
  end

  test "extracts generic device enrichment descriptors from top-level payloads" do
    payload = %{
      "device_enrichment" => %{
        "identity" => %{"serial" => "protect-serial-1"},
        "camera" => %{"vendor" => "Ubiquiti", "display_name" => "South Lot"},
        "streams" => [
          %{
            "id" => "high",
            "url" => "rtsp://protect.local/live/high?videocodec=h265",
            "auth_mode" => "api_key",
            "insecure_skip_verify" => true
          }
        ],
        "source" => %{
          "plugin_id" => "unifi-protect",
          "camera_host" => "protect.local",
          "insecure_skip_verify" => true
        }
      }
    }

    assert [
             %{
               "vendor" => "ubiquiti",
               "camera_id" => "protect-serial-1",
               "display_name" => "South Lot",
               "source_origin" => "rtsp://protect.local",
               "stream_profiles" => [
                 %{
                   "profile_name" => "high",
                   "source_origin" => "rtsp://protect.local",
                   "metadata" => %{"insecure_skip_verify" => true}
                 }
               ],
               "metadata" => %{
                 "plugin_id" => "unifi-protect",
                 "insecure_skip_verify" => true
               }
             }
           ] = InventoryIngestor.extract_camera_descriptors(payload)
  end

  test "derives camera availability and activity state from plugin events" do
    parent = self()
    observed_at = ~U[2026-03-23 15:45:10Z]

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    payload = %{
      "status" => "CRITICAL",
      "summary" => "camera stream unavailable",
      "camera_descriptors" => [
        %{
          "device_uid" => "device-state-1",
          "vendor" => "axis",
          "camera_id" => "cam-state-1",
          "display_name" => "Dock Camera",
          "stream_profiles" => [
            %{
              "profile_name" => "main",
              "profile_id" => "main-state-1",
              "codec_hint" => "h264"
            }
          ]
        }
      ],
      "events" => [
        %{
          "id" => "evt-camera-state-1",
          "time" => "2026-03-23T15:45:00Z",
          "class_uid" => 1008,
          "category_uid" => 1,
          "type_uid" => 100_801,
          "activity_id" => 1,
          "message" => "AXIS event: tns1:VideoSource/VideoLost",
          "unmapped" => %{
            "axis_ws_payload" => %{
              "params" => %{
                "notification" => %{
                  "topic" => "tns1:VideoSource/VideoLost"
                }
              }
            }
          }
        }
      ]
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{gateway_id: "gateway-state-1"},
               observed_at: observed_at,
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.availability_status == "unavailable"
    assert source_attrs.availability_reason == "AXIS event: tns1:VideoSource/VideoLost"
    assert source_attrs.last_activity_at == ~U[2026-03-23 15:45:00Z]
    assert source_attrs.last_event_at == ~U[2026-03-23 15:45:00Z]
    assert source_attrs.last_event_type == "tns1:VideoSource/VideoLost"
    assert source_attrs.last_event_message == "AXIS event: tns1:VideoSource/VideoLost"

    assert_receive {:profile_upsert, profile_attrs}
    assert profile_attrs.profile_name == "main"
  end

  test "derives each camera's availability from its own descriptor status in a fleet result" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    descriptor = fn device_uid, camera_id, availability ->
      %{
        "device_uid" => device_uid,
        "vendor" => "axis",
        "camera_id" => camera_id,
        "availability_status" => availability,
        "stream_profiles" => [%{"profile_name" => "main", "codec_hint" => "h264"}]
      }
    end

    payload = %{
      "status" => "WARNING",
      "summary" => "AXIS fleet: 1/2 cameras ok, 2 streams",
      "camera_descriptors" => [
        descriptor.("device-fleet-1", "cam-fleet-1", "available"),
        descriptor.("device-fleet-2", "cam-fleet-2", "degraded")
      ]
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{gateway_id: "gateway-fleet-1"},
               observed_at: ~U[2026-03-23 15:45:10Z],
               source_upsert: source_upsert,
               profile_upsert: fn attrs, _actor -> {:ok, attrs} end,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:source_upsert, first}
    assert_receive {:source_upsert, second}

    availability =
      Map.new([first, second], fn attrs ->
        {attrs.vendor_camera_id, attrs.availability_status}
      end)

    assert availability == %{"cam-fleet-1" => "available", "cam-fleet-2" => "degraded"}
  end

  test "skips malformed camera descriptors without failing ingestion" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    payload = %{
      "camera_descriptors" => [
        %{"name" => "missing-identifiers"},
        %{"device_uid" => "device-3", "vendor" => "axis", "camera_id" => "cam-3"}
      ]
    }

    assert :ok =
             InventoryIngestor.ingest(payload, %{},
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:source_upsert, source_attrs}
    assert source_attrs.vendor_camera_id == "cam-3"
    refute_receive {:source_upsert, %{vendor_camera_id: nil}}
  end

  # A failing descriptor is reported by camera and does not stop the rest of the
  # payload (add-camera-walls-and-dashboard-catalog, "One bad descriptor").
  test "a failed identity lookup mints no device, names its camera and spares the others" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor -> {:ok, attrs} end

    device_sync = fn descriptor, _status, _observed_at, _actor ->
      send(parent, {:device_sync, descriptor["camera_id"]})
      :ok
    end

    payload = %{
      "camera_descriptors" => [
        %{
          "vendor" => "synthetic-cam",
          "camera_id" => "cam-lookup-fail",
          "name" => "cam01.example.com",
          "identity" => %{
            "mac" => "02:00:00:00:11:22",
            "ip" => "192.0.2.50"
          }
        },
        %{
          "device_uid" => "device-healthy",
          "vendor" => "synthetic-cam",
          "camera_id" => "cam-healthy",
          "name" => "cam02.example.com"
        }
      ]
    }

    resolve = fn
      %{"camera_id" => "cam-lookup-fail"}, _status, _actor ->
        {:error, {:identifier_lookup_failed, :db_timeout}}

      _descriptor, _status, _actor ->
        {:ok, nil}
    end

    assert {:error,
            {:camera_inventory_sync_failed,
             [
               %{
                 vendor: "synthetic-cam",
                 vendor_camera_id: "cam-lookup-fail",
                 reason: {:identifier_lookup_failed, :db_timeout}
               }
             ]}} =
             InventoryIngestor.ingest(payload, %{},
               source_upsert: source_upsert,
               profile_upsert: profile_upsert,
               resolve_device_uid: resolve,
               device_sync: device_sync
             )

    assert_receive {:device_sync, "cam-healthy"}
    assert_receive {:source_upsert, %{vendor_camera_id: "cam-healthy"}}
    refute_receive {:device_sync, "cam-lookup-fail"}
    refute_receive {:source_upsert, %{vendor_camera_id: "cam-lookup-fail"}}
  end

  test "a refusal names every refused camera and the payload's other cameras still ingest" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs.vendor_camera_id})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    device_sync = fn
      %{"camera_id" => "cam-agent-" <> _}, _status, _observed_at, _actor ->
        {:error, :agent_managed_source_device}

      _descriptor, _status, _observed_at, _actor ->
        :ok
    end

    payload = %{
      "camera_descriptors" =>
        for camera_id <- ["cam-agent-1", "cam-plain", "cam-agent-2"] do
          %{
            "device_uid" => "device-#{camera_id}",
            "vendor" => "synthetic-cam",
            "camera_id" => camera_id
          }
        end
    }

    assert {:refused, :agent_managed_source_device, %{refused_cameras: refused}} =
             InventoryIngestor.ingest(payload, %{},
               source_upsert: source_upsert,
               profile_upsert: fn attrs, _actor -> {:ok, attrs} end,
               resolve_device_uid: fn _descriptor, _status, _actor -> {:ok, nil} end,
               device_sync: device_sync
             )

    assert refused ==
             for(
               camera_id <- ["cam-agent-1", "cam-agent-2"],
               do: %{
                 vendor: "synthetic-cam",
                 vendor_camera_id: camera_id,
                 reason: :agent_managed_source_device
               }
             )

    assert_receive {:source_upsert, "cam-plain"}
    refute_receive {:source_upsert, "cam-agent-" <> _}
  end

  test "profiles keep only an origin, and the discovering assignment comes from host provenance" do
    # Invented addresses and ids.
    assignment_id = "3c9a1f7e-2b4d-4e8a-9c1b-5d6e7f8a9b01"
    parent = self()

    payload = %{
      "camera_descriptors" => [
        %{
          "device_uid" => "device-origin",
          "vendor" => "ubiquiti",
          "camera_id" => "cam-origin",
          "source_url" => "rtsp://viewer:secret@192.0.2.30/live",
          # The plugin's own claim is never trusted.
          "discovery_assignment_id" => "3c9a1f7e-2b4d-4e8a-9c1b-5d6e7f8a9b99",
          "stream_profiles" => [
            %{"name" => "reported", "source_origin" => "rtsps://192.0.2.31:7441"},
            %{
              "name" => "older-plugin",
              "source_url_override" => "rtsps://192.0.2.32:7441/AbCdEf"
            },
            %{"name" => "camera-level"},
            %{
              "name" => "allowlist",
              "metadata" => %{"rtsps_alias" => "AbCdEf", "width" => 1920, "vendor_note" => "x"}
            }
          ]
        }
      ]
    }

    for {status, expected_assignment} <- [
          {%{plugin_provenance: %{"assignment_id" => assignment_id}}, assignment_id},
          {%{plugin_provenance: %{"assignment_id" => "not-a-uuid"}}, :absent},
          {%{}, :absent}
        ] do
      assert :ok =
               InventoryIngestor.ingest(payload, status,
                 source_upsert: fn attrs, _actor ->
                   send(parent, {:source_upsert, attrs})
                   {:ok, %{id: Ecto.UUID.generate()}}
                 end,
                 profile_upsert: fn attrs, _actor ->
                   send(parent, {:profile_upsert, attrs})
                   {:ok, attrs}
                 end,
                 resolve_device_uid: &preserve_explicit_device_uid/3,
                 device_sync: fn _, _, _, _ -> :ok end
               )

      assert_receive {:source_upsert, source_attrs}
      refute Map.has_key?(source_attrs, :source_url)

      case expected_assignment do
        :absent -> refute Map.has_key?(source_attrs, :discovery_assignment_id)
        id -> assert source_attrs.discovery_assignment_id == id
      end

      profiles =
        for _profile <- 1..4, into: %{} do
          assert_receive {:profile_upsert, attrs}
          refute Map.has_key?(attrs, :source_url_override)
          {attrs.profile_name, attrs}
        end

      assert profiles["reported"].source_origin == "rtsps://192.0.2.31:7441"
      assert profiles["older-plugin"].source_origin == "rtsps://192.0.2.32:7441"
      assert profiles["camera-level"].source_origin == "rtsp://192.0.2.30"
      assert profiles["allowlist"].metadata == %{"width" => 1920}
    end
  end

  test "legacy axis payload never derives a camera id from a hostname" do
    status = %{
      plugin_id: "axis-camera",
      agent_id: "agent-cam-1",
      gateway_id: "gw-1",
      partition: "default"
    }

    hostname_only = %{
      "metadata" => %{"plugin" => "axis-camera"},
      "camera_host" => "cam01.example.com",
      "device_info" => %{"ProdType" => "Network Camera"},
      "streams" => [%{"id" => "main", "url" => "rtsp://192.0.2.40/axis-media/media.amp"}]
    }

    assert :ok =
             InventoryIngestor.ingest(hostname_only, status,
               source_upsert: fn attrs, _ ->
                 flunk("hostname-only axis payload must not upsert source: #{inspect(attrs)}")
               end,
               profile_upsert: fn attrs, _ ->
                 flunk("hostname-only axis payload must not upsert profile: #{inspect(attrs)}")
               end,
               device_sync: fn _, _, _, _ -> :ok end
             )

    parent = self()

    for mac <- ["00:00:5e:00:53:41", "00:00:5e:00:53:42"] do
      payload = %{
        "metadata" => %{"plugin" => "axis-camera"},
        "camera_host" => "cam01.example.com",
        "device_info" => %{"MACAddress" => mac},
        "streams" => [%{"id" => "main", "url" => "rtsp://192.0.2.40/axis-media/media.amp"}]
      }

      assert :ok =
               InventoryIngestor.ingest(payload, status,
                 source_upsert: fn attrs, _ ->
                   send(parent, {:axis_source, attrs.vendor_camera_id, attrs.device_uid})
                   {:ok, %{id: Ecto.UUID.generate()}}
                 end,
                 profile_upsert: fn attrs, _ -> {:ok, attrs} end,
                 resolve_device_uid: &preserve_explicit_device_uid/3,
                 device_sync: fn _, _, _, _ -> :ok end
               )
    end

    assert_receive {:axis_source, id_a, uid_a}
    assert_receive {:axis_source, id_b, uid_b}
    assert id_a != id_b
    assert uid_a != uid_b
    refute id_a == "cam01.example.com"
  end

  test "axis device_enrichment payload applies the axis identity rule, never a hostname" do
    status = %{
      plugin_id: "axis-camera",
      agent_id: "agent-cam-1",
      gateway_id: "gw-1",
      partition: "default"
    }

    enrichment_payload = fn host, identity ->
      %{
        "camera_host" => host,
        "device_enrichment" => %{
          "identity" => identity,
          "camera" => %{"vendor" => "AXIS", "model" => "M3045"},
          "streams" => [
            %{"id" => "main", "url" => "rtsp://192.0.2.40/axis-media/media.amp"}
          ],
          "source" => %{"plugin_id" => "axis-camera"}
        }
      }
    end

    for identity <- [%{}, %{"mac" => "00:00:00:00:00:00"}, %{"mac" => "ff:ff:ff:ff:ff:ff"}] do
      assert :ok =
               InventoryIngestor.ingest(
                 enrichment_payload.("cam01.example.com", identity),
                 status,
                 source_upsert: fn attrs, _ ->
                   flunk("unexpected source upsert: #{inspect(attrs)}")
                 end,
                 profile_upsert: fn attrs, _ ->
                   flunk("unexpected profile upsert: #{inspect(attrs)}")
                 end,
                 device_sync: fn _, _, _, _ -> :ok end
               )
    end

    parent = self()

    cases = [
      {"cam01.example.com", %{"serial" => "ACCC8E000001", "mac" => "00:00:5e:00:53:43"},
       "ACCC8E000001"},
      {"cam01.example.com", %{"mac" => "00:00:5e:00:53:43"}, "00005E005343"},
      {"192.0.2.41", %{"mac" => "00:00:00:00:00:00"}, "192.0.2.41"}
    ]

    for {host, identity, expected} <- cases do
      assert :ok =
               InventoryIngestor.ingest(enrichment_payload.(host, identity), status,
                 source_upsert: fn attrs, _ ->
                   send(parent, {:axis_enrichment_source, attrs.vendor_camera_id})
                   {:ok, %{id: Ecto.UUID.generate()}}
                 end,
                 profile_upsert: fn attrs, _ -> {:ok, attrs} end,
                 resolve_device_uid: fn descriptor, _status, _actor ->
                   "sr:" <> descriptor["camera_id"]
                 end,
                 device_sync: fn _, _, _, _ -> :ok end
               )

      assert_receive {:axis_enrichment_source, ^expected}
    end
  end

  test "legacy axis payload skips a placeholder MAC for a valid alternate MAC field" do
    status = %{
      plugin_id: "axis-camera",
      agent_id: "agent-cam-1",
      gateway_id: "gw-1",
      partition: "default"
    }

    payload = %{
      "metadata" => %{"plugin" => "axis-camera"},
      "camera_host" => "192.0.2.42",
      "device_info" => %{
        "MACAddress" => "00:00:00:00:00:00",
        "root.Network.eth0.MACAddress" => "00:00:5e:00:53:44"
      },
      "streams" => [%{"id" => "main", "url" => "rtsp://192.0.2.42/axis-media/media.amp"}]
    }

    parent = self()

    assert :ok =
             InventoryIngestor.ingest(payload, status,
               source_upsert: fn attrs, _ ->
                 send(parent, {:axis_source, attrs.vendor_camera_id})
                 {:ok, %{id: Ecto.UUID.generate()}}
               end,
               profile_upsert: fn attrs, _ -> {:ok, attrs} end,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:axis_source, "00005E005344"}
  end

  describe "axis descriptors from plugin builds that named a camera by its host" do
    setup do
      status = %{
        plugin_id: "axis-camera",
        agent_id: "agent-cam-1",
        gateway_id: "gw-1",
        partition: "default",
        plugin_provenance: %{"assignment_id" => Ecto.UUID.generate()}
      }

      %{status: status}
    end

    defp legacy_axis_descriptor(camera_id, device_uid, host \\ "cam01.example.com") do
      %{
        "device_uid" => device_uid,
        "vendor" => "axis",
        "camera_id" => camera_id,
        "display_name" => "AXIS M3045",
        "source_url" => "rtsp://192.0.2.43/axis-media/media.amp",
        "metadata" => %{"camera_host" => host, "plugin_id" => "axis-camera"},
        "stream_profiles" => [
          %{
            "profile_name" => "main",
            "vendor_profile_id" => "main",
            "source_url_override" => "rtsp://192.0.2.43/axis-media/media.amp",
            "rtsp_transport" => "tcp"
          }
        ]
      }
    end

    defp ingest_recording(payload, status) do
      parent = self()

      InventoryIngestor.ingest(payload, status,
        source_upsert: fn attrs, _ ->
          send(parent, {:legacy_axis_source, attrs.vendor_camera_id, attrs.device_uid})
          {:ok, %{id: Ecto.UUID.generate()}}
        end,
        profile_upsert: fn attrs, _ -> {:ok, attrs} end,
        resolve_device_uid: &preserve_explicit_device_uid/3,
        device_sync: fn _, _, _, _ -> :ok end
      )
    end

    test "top-level hostname camera id is replaced by the MAC in device_uid", %{status: status} do
      payload = %{
        "camera_descriptors" => [
          legacy_axis_descriptor("cam01.example.com", "00:00:5e:00:53:45")
        ]
      }

      assert :ok = ingest_recording(payload, status)
      assert_receive {:legacy_axis_source, "00005E005345", "00005E005345"}
    end

    test "nested hostname camera id is replaced by the MAC in device_uid", %{status: status} do
      payload = %{
        "details" => %{
          "camera_descriptors" => [
            legacy_axis_descriptor("cam01.example.com", "00:00:5e:00:53:46")
          ]
        }
      }

      assert :ok = ingest_recording(payload, status)
      assert_receive {:legacy_axis_source, "00005E005346", "00005E005346"}
    end

    test "hostname camera id without a MAC is refused and the snapshot is not complete",
         %{status: status} do
      for payload <- [
            %{
              "inventory_complete" => true,
              "camera_descriptors" => [
                legacy_axis_descriptor("cam01.example.com", "cam01.example.com")
              ]
            },
            %{
              "details" => %{
                "inventory_complete" => true,
                "camera_descriptors" => [
                  legacy_axis_descriptor("cam01.example.com", "cam01.example.com")
                ]
              }
            }
          ] do
        assert {:refused, :missing_camera_identity, %{skipped_count: 1}} =
                 ingest_recording(payload, status)
      end

      refute_received {:legacy_axis_source, _, _}
    end

    test "a hostname shaped like a MAC is refused, never taken as hardware identity",
         %{status: status} do
      host = "cafe-00000001"

      for payload <- [
            %{"camera_descriptors" => [legacy_axis_descriptor(host, host, host)]},
            %{"details" => %{"camera_descriptors" => [legacy_axis_descriptor(host, host, host)]}}
          ] do
        assert InventoryIngestor.extract_camera_descriptors(payload) == []

        assert {:refused, :missing_camera_identity, %{skipped_count: 1}} =
                 ingest_recording(payload, status)
      end

      refute_received {:legacy_axis_source, _, _}
    end

    test "a camera whose DNS name equals its reported MAC is accepted on that MAC",
         %{status: status} do
      host = "00408C123456"

      descriptor =
        host
        |> legacy_axis_descriptor(host, host)
        |> put_in(["metadata", "mac_address"], "00:40:8C:12:34:56")

      for payload <- [
            %{"camera_descriptors" => [descriptor]},
            %{"details" => %{"camera_descriptors" => [descriptor]}}
          ] do
        assert :ok = ingest_recording(payload, status)
        assert_receive {:legacy_axis_source, "00408C123456", "00408C123456"}
      end
    end

    test "a separate HTTP port keys a serial-less camera by its effective endpoint",
         %{status: status} do
      for port <- ["8443", "9443"] do
        descriptor =
          "192.0.2.45"
          |> legacy_axis_descriptor("192.0.2.45", "192.0.2.45")
          |> put_in(["metadata", "camera_endpoint"], "192.0.2.45:" <> port)

        assert :ok = ingest_recording(%{"camera_descriptors" => [descriptor]}, status)
      end

      assert_receive {:legacy_axis_source, "192.0.2.45:8443", "192.0.2.45:8443"}
      assert_receive {:legacy_axis_source, "192.0.2.45:9443", "192.0.2.45:9443"}
    end

    test "IP endpoints sharing an address are keyed apart by their ports", %{status: status} do
      for host <- ["192.0.2.45:8443", "192.0.2.45:9443"] do
        payload = %{"camera_descriptors" => [legacy_axis_descriptor(host, host, host)]}
        assert :ok = ingest_recording(payload, status)
      end

      assert_receive {:legacy_axis_source, "192.0.2.45:8443", "192.0.2.45:8443"}
      assert_receive {:legacy_axis_source, "192.0.2.45:9443", "192.0.2.45:9443"}
    end

    test "a numeric hostname is not an IP literal", %{status: status} do
      payload = %{"camera_descriptors" => [legacy_axis_descriptor("1234", "1234", "1234")]}

      assert {:refused, :missing_camera_identity, %{skipped_count: 1}} =
               ingest_recording(payload, status)

      refute_received {:legacy_axis_source, _, _}
    end

    test "a single camera's device info supplies the MAC its descriptor lacks",
         %{status: status} do
      descriptor = legacy_axis_descriptor("cam01.example.com", "00:00:00:00:00:00")

      device_info = %{
        "MACAddress" => "00:00:00:00:00:00",
        "root.Network.eth0.MACAddress" => "00:00:5e:00:53:48"
      }

      for payload <- [
            %{"camera_descriptors" => [descriptor], "device_info" => device_info},
            %{"details" => %{"camera_descriptors" => [descriptor], "device_info" => device_info}}
          ] do
        assert :ok = ingest_recording(payload, status)
        assert_receive {:legacy_axis_source, "00005E005348", "00005E005348"}
      end
    end

    test "device info is never borrowed across cameras of one payload", %{status: status} do
      payload = %{
        "device_info" => %{"MACAddress" => "00:00:5e:00:53:49"},
        "camera_descriptors" => [
          legacy_axis_descriptor("cam01.example.com", "cam01.example.com"),
          legacy_axis_descriptor("cam02.example.com", "cam02.example.com", "cam02.example.com")
        ]
      }

      assert {:refused, :missing_camera_identity, %{skipped_count: 2}} =
               ingest_recording(payload, status)

      refute_received {:legacy_axis_source, _, _}
    end

    test "refused descriptors are not returned by extract_camera_descriptors/1" do
      payload = %{
        "camera_descriptors" => [
          legacy_axis_descriptor("cam01.example.com", "cam01.example.com")
        ]
      }

      assert InventoryIngestor.extract_camera_descriptors(payload) == []
    end

    test "an explicit camera id that is not the host is kept", %{status: status} do
      payload = %{
        "camera_descriptors" => [legacy_axis_descriptor("ACCC8E000002", "ACCC8E000002")]
      }

      assert :ok = ingest_recording(payload, status)
      assert_receive {:legacy_axis_source, "ACCC8E000002", "ACCC8E000002"}
    end
  end

  test "legacy axis payload takes the first non-blank serial field" do
    status = %{
      plugin_id: "axis-camera",
      agent_id: "agent-cam-1",
      gateway_id: "gw-1",
      partition: "default"
    }

    payload = %{
      "metadata" => %{"plugin" => "axis-camera"},
      "camera_host" => "cam01.example.com",
      "device_info" => %{
        "S.Nbr" => " ",
        "SerialNumber" => "ACCC8E000003",
        "MACAddress" => "00:00:5e:00:53:47"
      },
      "streams" => [%{"id" => "main", "url" => "rtsp://192.0.2.44/axis-media/media.amp"}]
    }

    parent = self()

    assert :ok =
             InventoryIngestor.ingest(payload, status,
               source_upsert: fn attrs, _ ->
                 send(parent, {:axis_source, attrs.vendor_camera_id})
                 {:ok, %{id: Ecto.UUID.generate()}}
               end,
               profile_upsert: fn attrs, _ -> {:ok, attrs} end,
               resolve_device_uid: &preserve_explicit_device_uid/3,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_receive {:axis_source, "ACCC8E000003"}
  end

  test "legacy axis payload keys a MAC-less camera at an IP endpoint by that endpoint" do
    status = %{
      plugin_id: "axis-camera",
      agent_id: "agent-cam-1",
      gateway_id: "gw-1",
      partition: "default"
    }

    parent = self()

    for host <- ["192.0.2.45:8443", "[2001:db8::45]:8443", "[2001:db8::46]", "192.0.2.47"] do
      payload = %{
        "metadata" => %{"plugin" => "axis-camera"},
        "camera_host" => host,
        "device_info" => %{"ProdType" => "Network Camera"},
        "streams" => [%{"id" => "main", "url" => "rtsp://192.0.2.45/axis-media/media.amp"}]
      }

      assert :ok =
               InventoryIngestor.ingest(payload, status,
                 source_upsert: fn attrs, _ ->
                   send(parent, {:axis_source, attrs.vendor_camera_id})
                   {:ok, %{id: Ecto.UUID.generate()}}
                 end,
                 profile_upsert: fn attrs, _ -> {:ok, attrs} end,
                 resolve_device_uid: &preserve_explicit_device_uid/3,
                 device_sync: fn _, _, _, _ -> :ok end
               )
    end

    assert_receive {:axis_source, "192.0.2.45:8443"}
    assert_receive {:axis_source, "[2001:db8::45]:8443"}
    assert_receive {:axis_source, "2001:db8::46"}
    assert_receive {:axis_source, "192.0.2.47"}
  end

  test "legacy axis payload refuses a numeric hostname as an IP fallback" do
    status = %{
      plugin_id: "axis-camera",
      agent_id: "agent-cam-1",
      gateway_id: "gw-1",
      partition: "default"
    }

    payload = %{
      "metadata" => %{"plugin" => "axis-camera"},
      "camera_host" => "1234",
      "device_info" => %{"ProdType" => "Network Camera"},
      "streams" => [%{"id" => "main", "url" => "rtsp://192.0.2.46/axis-media/media.amp"}]
    }

    assert :ok =
             InventoryIngestor.ingest(payload, status,
               source_upsert: fn attrs, _ ->
                 flunk("numeric hostname must not key a camera: #{inspect(attrs)}")
               end,
               profile_upsert: fn attrs, _ -> {:ok, attrs} end,
               device_sync: fn _, _, _, _ -> :ok end
             )
  end

  defp preserve_explicit_device_uid(_descriptor, _status, _actor), do: nil
end
