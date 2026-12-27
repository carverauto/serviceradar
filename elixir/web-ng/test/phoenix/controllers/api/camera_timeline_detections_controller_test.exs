defmodule ServiceRadarWebNGWeb.Api.CameraTimelineDetectionsControllerTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.CameraTimelineController
  alias ServiceRadarWebNGWeb.Auth.NarrowScopes

  @moduletag :db_free

  @camera_id "11111111-1111-4111-8111-111111111111"
  @profile_id "22222222-2222-4222-8222-222222222222"
  @entry_id "33333333-3333-4333-8333-333333333333"
  @frame_person_id "44444444-4444-4444-8444-444444444444"
  @frame_vehicle_id "55555555-5555-4555-8555-555555555555"
  @highlight_frame_id "66666666-6666-4666-8666-666666666666"
  @from_us 1_700_000_000_000_000
  @to_us 1_700_003_600_000_000

  describe "clips/2" do
    test "refuses unauthenticated scope with 401 and forbidden scope with 403" do
      unauth_conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/clips?from=#{@from_us}&to=#{@to_us}")
        |> assign(:current_scope, nil)
        |> CameraTimelineController.clips(%{
          "camera_source_id" => @camera_id,
          "from" => "#{@from_us}",
          "to" => "#{@to_us}"
        })

      assert unauth_conn.status == 401
      assert Jason.decode!(unauth_conn.resp_body) == %{"error" => "unauthorized"}
      assert get_resp_header(unauth_conn, "cache-control") == ["private, no-store"]
      assert get_resp_header(unauth_conn, "x-content-type-options") == ["nosniff"]

      live_only_scope = synthetic_scope(["devices.view", "devices.cameras.view"])

      forbidden_conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/clips?from=#{@from_us}&to=#{@to_us}")
        |> assign(:current_scope, live_only_scope)
        |> put_private(:camera_timeline_clips_opts,
          source_fn: fn _scope, _id -> {:error, :permission_revoked} end
        )
        |> CameraTimelineController.clips(%{
          "camera_source_id" => @camera_id,
          "from" => "#{@from_us}",
          "to" => "#{@to_us}"
        })

      assert forbidden_conn.status == 403
      assert Jason.decode!(forbidden_conn.resp_body) == %{"error" => "forbidden"}
    end

    test "serializes clips, markers, counts, label_counts, and source_counts with mode/category/min_confidence filtering" do
      scope = synthetic_scope(["devices.cameras.recordings.view"])
      source = %{id: @camera_id, device_uid: "sr:synthetic-cam-1"}

      catalog_entry = %{
        id: @entry_id,
        entry_id: @entry_id,
        recording_block_id: "77777777-7777-4777-8777-777777777777",
        camera_source_id: @camera_id,
        stream_profile_id: @profile_id,
        timeline_start_us: @from_us,
        timeline_end_us: @to_us,
        local_state: :present,
        archive_state: :verified,
        quarantine_reason: nil,
        fragment_count: 60,
        has_thumbnail: true
      }

      visual_frames = [
        %{
          id: @frame_person_id,
          catalog_entry_id: @entry_id,
          fragment_sequence: 10,
          timeline_ts_us: @from_us + 10_000_000,
          scene_suppressed: false,
          detections: [
            %{
              object_class: "person",
              confidence: 0.92,
              bbox: [0.1, 0.2, 0.4, 0.8],
              dominant_colors: ["blue"]
            }
          ]
        },
        %{
          id: @frame_vehicle_id,
          catalog_entry_id: @entry_id,
          fragment_sequence: 20,
          timeline_ts_us: @from_us + 30_000_000,
          scene_suppressed: false,
          detections: [
            %{
              object_class: "vehicle",
              confidence: 0.45,
              bbox: [0.3, 0.4, 0.9, 0.9],
              dominant_colors: ["white"]
            }
          ]
        }
      ]

      camera_events = [
        %{
          id: "ev-synthetic-1",
          time_us: @from_us + 50_000_000,
          log_provider: "synthetic-camera",
          log_name: "mqtt_events",
          severity_id: 2,
          message: "Motion zone triggered",
          metadata: %{"axis_topic" => "tns1:VideoSource/MotionAlarm"},
          unmapped: %{}
        }
      ]

      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, [catalog_entry]} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, visual_frames} end,
        camera_events_loader: fn _cam, _from, _to -> {:ok, camera_events} end
      }

      # Full window without filters returns smart + basic clips and facets.
      full_conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/clips")
        |> assign(:current_scope, scope)
        |> put_private(:camera_timeline_clips_opts,
          source_fn: fn ^scope, @camera_id -> {:ok, scope, source} end,
          loaders: loaders
        )
        |> CameraTimelineController.clips(%{
          "camera_source_id" => @camera_id,
          "from" => "#{@from_us}",
          "to" => "#{@to_us}",
          "stream_profile_id" => @profile_id
        })

      assert full_conn.status == 200
      assert get_resp_header(full_conn, "cache-control") == ["private, no-store"]
      data = Jason.decode!(full_conn.resp_body)["data"]

      assert data["camera_source_id"] == @camera_id
      assert data["from_us"] == @from_us
      assert data["to_us"] == @to_us
      assert data["page"] == 1
      assert data["per_page"] == 12
      assert data["total_count"] == 3
      assert data["total_pages"] == 1

      assert data["counts"]["all"] == 3
      assert data["counts"]["smart"] == 2
      assert data["counts"]["basic"] == 1
      assert data["counts"]["person"] == 1
      assert data["counts"]["vehicle"] == 1
      assert data["counts"]["camera_event"] == 1

      assert data["source_counts"]["visual_ai"] == 2
      assert data["source_counts"]["mqtt"] == 1
      assert length(data["label_counts"]) == 3
      assert length(data["markers"]) == 3

      assert Enum.all?(data["clips"], fn clip ->
               is_binary(clip["category"]) and is_binary(clip["smart_type"]) and
                 is_binary(clip["source_kind"]) and is_binary(clip["copy_state"])
             end)

      # Filtering by mode=smart, category=person, min_confidence=80 keeps only the person clip.
      filtered_conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/clips")
        |> assign(:current_scope, scope)
        |> put_private(:camera_timeline_clips_opts,
          source_fn: fn ^scope, @camera_id -> {:ok, scope, source} end,
          loaders: loaders
        )
        |> CameraTimelineController.clips(%{
          "camera_source_id" => @camera_id,
          "from_us" => "#{@from_us}",
          "to_us" => "#{@to_us}",
          "mode" => "smart",
          "category" => "person",
          "min_confidence" => "80"
        })

      assert filtered_conn.status == 200
      filtered_data = Jason.decode!(filtered_conn.resp_body)["data"]

      assert filtered_data["total_count"] == 1
      assert [clip] = filtered_data["clips"]
      assert clip["category"] == "person"
      assert clip["smart_type"] == "smart"
      assert clip["source_kind"] == "visual_ai"
      assert clip["confidence"] == 0.92
      assert filtered_data["counts"]["person"] == 1
      assert filtered_data["counts"]["vehicle"] == 0
    end
  end

  describe "overlays/2" do
    test "refuses unauthenticated scope with 401 and forbidden scope with 403" do
      unauth_conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/overlays?from=#{@from_us}&to=#{@to_us}")
        |> assign(:current_scope, nil)
        |> CameraTimelineController.overlays(%{
          "camera_source_id" => @camera_id,
          "from" => "#{@from_us}",
          "to" => "#{@to_us}"
        })

      assert unauth_conn.status == 401
      assert Jason.decode!(unauth_conn.resp_body) == %{"error" => "unauthorized"}

      live_only_scope = synthetic_scope(["devices.view", "devices.cameras.view"])

      forbidden_conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/overlays?from=#{@from_us}&to=#{@to_us}")
        |> assign(:current_scope, live_only_scope)
        |> put_private(:camera_timeline_overlay_opts,
          source_fn: fn _scope, _id -> {:error, :permission_revoked} end
        )
        |> CameraTimelineController.overlays(%{
          "camera_source_id" => @camera_id,
          "from" => "#{@from_us}",
          "to" => "#{@to_us}"
        })

      assert forbidden_conn.status == 403
      assert Jason.decode!(forbidden_conn.resp_body) == %{"error" => "forbidden"}
    end

    test "returns 400 invalid_request for invalid or oversized windows" do
      scope = synthetic_scope(["devices.cameras.recordings.view"])
      source = %{id: @camera_id}
      too_large_to = @from_us + 32 * 86_400 * 1_000_000

      for params <- [
            %{"camera_source_id" => @camera_id},
            %{"camera_source_id" => @camera_id, "from" => "#{@to_us}", "to" => "#{@from_us}"},
            %{"camera_source_id" => @camera_id, "from" => "#{@from_us}", "to" => "#{too_large_to}"}
          ] do
        conn =
          :get
          |> conn("/api/cameras/#{@camera_id}/timeline/overlays")
          |> assign(:current_scope, scope)
          |> put_private(:camera_timeline_overlay_opts,
            source_fn: fn ^scope, @camera_id -> {:ok, scope, source} end
          )
          |> CameraTimelineController.overlays(params)

        assert conn.status == 400
        assert Jason.decode!(conn.resp_body) == %{"error" => "invalid_request"}
      end
    end

    test "normalizes, deduplicates, filters by min_confidence, and includes highlight_frame overlay" do
      scope = synthetic_scope(["devices.cameras.recordings.view"])
      source = %{id: @camera_id}
      ts = @from_us + 15_000_000

      request_fn = fn subject, payload_json, _opts ->
        payload = Jason.decode!(payload_json)
        assert subject == "vantage.rpc.frame_overlay.v1"

        if Map.has_key?(payload, "visual_frame_id") do
          assert payload["visual_frame_id"] == @highlight_frame_id

          {:ok,
           %{
             "status" => "ok",
             "detections" => [
               %{
                 "visual_frame_id" => @highlight_frame_id,
                 "timeline_ts_us" => ts + 5_000_000,
                 "bbox" => %{"x" => 0.1, "y" => 0.2, "w" => 0.3, "h" => 0.4},
                 "object_class" => "person",
                 "score" => 0.88,
                 "dominant_colors" => ["red"],
                 "time_basis" => "camera_reported"
               }
             ]
           }}
        else
          {:ok,
           %{
             "status" => "ok",
             "detections" => [
               %{
                 "visual_frame_id" => @frame_person_id,
                 "timeline_ts_us" => ts,
                 "bbox" => [0.2, 0.2, 0.5, 0.7],
                 "object_class" => "person",
                 "score" => 0.91,
                 "dominant_colors" => ["black"],
                 "time_basis" => "received"
               },
               # Duplicate detection should collapse.
               %{
                 "visual_frame_id" => @frame_person_id,
                 "timeline_ts_us" => ts,
                 "bbox" => [0.2, 0.2, 0.5, 0.7],
                 "object_class" => "person",
                 "score" => 0.91,
                 "dominant_colors" => ["black"],
                 "time_basis" => "received"
               },
               # Low-confidence detection should be excluded by min_confidence=60.
               %{
                 "visual_frame_id" => @frame_vehicle_id,
                 "timeline_ts_us" => ts + 1_000_000,
                 "bbox" => [0.1, 0.1, 0.8, 0.8],
                 "object_class" => "vehicle",
                 "score" => 0.35,
                 "dominant_colors" => ["silver"],
                 "time_basis" => "received"
               }
             ]
           }}
        end
      end

      conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/overlays")
        |> assign(:current_scope, scope)
        |> put_private(:camera_timeline_overlay_opts,
          source_fn: fn ^scope, @camera_id -> {:ok, scope, source} end,
          authorize_fn: fn s -> {:ok, s} end,
          source_reader: fn _s -> {:ok, [source]} end,
          vantage_rpc_enabled: true,
          vantage_opts: [request_fn: request_fn]
        )
        |> CameraTimelineController.overlays(%{
          "camera_source_id" => @camera_id,
          "from" => "#{@from_us}",
          "to" => "#{@to_us}",
          "stream_profile_id" => @profile_id,
          "highlight_frame_id" => @highlight_frame_id,
          "min_confidence" => "60"
        })

      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      data = Jason.decode!(conn.resp_body)["data"]

      assert data["camera_source_id"] == @camera_id
      assert data["from_us"] == @from_us
      assert data["to_us"] == @to_us
      assert data["vantage_available"] == true
      assert length(data["detections"]) == 2

      [highlight, window_det] = data["detections"]
      assert highlight["visual_frame_id"] == @highlight_frame_id
      assert_in_delta Enum.at(highlight["bbox"], 0), 0.1, 0.0001
      assert_in_delta Enum.at(highlight["bbox"], 1), 0.2, 0.0001
      assert_in_delta Enum.at(highlight["bbox"], 2), 0.4, 0.0001
      assert_in_delta Enum.at(highlight["bbox"], 3), 0.6, 0.0001
      assert highlight["object_class"] == "person"
      assert highlight["score"] == 0.88
      assert highlight["time_basis"] == "camera_reported"

      assert window_det["visual_frame_id"] == @frame_person_id
      assert window_det["bbox"] == [0.2, 0.2, 0.5, 0.7]
      assert window_det["score"] == 0.91
    end

    test "returns 200 with vantage_available false and empty detections when Vantage is unavailable" do
      scope = synthetic_scope(["devices.cameras.recordings.view"])
      source = %{id: @camera_id}

      conn =
        :get
        |> conn("/api/cameras/#{@camera_id}/timeline/overlays")
        |> assign(:current_scope, scope)
        |> put_private(:camera_timeline_overlay_opts,
          source_fn: fn ^scope, @camera_id -> {:ok, scope, source} end,
          authorize_fn: fn s -> {:ok, s} end,
          source_reader: fn _s -> {:ok, [source]} end,
          vantage_rpc_enabled: false
        )
        |> CameraTimelineController.overlays(%{
          "camera_source_id" => @camera_id,
          "from" => "#{@from_us}",
          "to" => "#{@to_us}"
        })

      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]

      assert Jason.decode!(conn.resp_body) == %{
               "data" => %{
                 "camera_source_id" => @camera_id,
                 "from_us" => @from_us,
                 "to_us" => @to_us,
                 "vantage_available" => false,
                 "detections" => []
               }
             }
    end
  end

  describe "NarrowScopes mobile allowlist" do
    test "allows search, timeline clips, and timeline overlays for mobile tokens" do
      assert NarrowScopes.allowed?(["mobile"], "GET", "/api/cameras/search")
      assert NarrowScopes.allowed?(["mobile"], "GET", "/api/cameras/#{@camera_id}/timeline/clips")
      assert NarrowScopes.allowed?(["mobile"], "GET", "/api/cameras/#{@camera_id}/timeline/overlays")
    end
  end

  defp synthetic_scope(perms) do
    user_id = Ecto.UUID.generate()
    if !Process.whereis(Cache), do: start_supervised!(Cache)
    Cache.put(user_id, %AuthorizationContext{permissions: MapSet.new(perms)})
    on_exit(fn -> Cache.invalidate(user_id) end)

    %Scope{
      user: %{
        id: user_id,
        email: "synthetic-operator@example.com",
        timezone: "Etc/UTC"
      },
      permissions: MapSet.new(perms)
    }
  end
end
