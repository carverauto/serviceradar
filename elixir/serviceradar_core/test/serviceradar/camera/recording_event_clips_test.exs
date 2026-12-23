defmodule ServiceRadar.Camera.RecordingEventClipsTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Forbidden
  alias ServiceRadar.Camera.AnalysisResultIngestor
  alias ServiceRadar.Camera.InventoryIngestor
  alias ServiceRadar.Camera.RecordingEventClips
  alias ServiceRadar.Camera.TimelineEventLoader
  alias ServiceRadar.Camera.TimelineVisibility

  @camera_id "11111111-1111-4111-8111-111111111111"
  @profile_id "22222222-2222-4222-8222-222222222222"
  @entry_1_id "33333333-3333-4333-8333-333333333333"
  @entry_2_id "44444444-4444-4444-8444-444444444444"
  @quarantined_entry_id "55555555-5555-4555-8555-555555555555"
  @block_1_id "66666666-6666-4666-8666-666666666666"
  @block_2_id "77777777-7777-4777-8777-777777777777"
  @frame_1_id "88888888-8888-4888-8888-888888888881"
  @frame_2_id "88888888-8888-4888-8888-888888888882"
  @frame_3_id "88888888-8888-4888-8888-888888888883"
  @frame_4_id "88888888-8888-4888-8888-888888888884"
  @frame_q_id "88888888-8888-4888-8888-888888888885"

  @base_us 1_760_000_000_000_000

  describe "list_clips/3 coalescing, classification, and fallback" do
    test "coalesces adjacent detections, excludes quarantined entries, and adds recording fallback segments" do
      entries = [
        playable_entry(
          @entry_1_id,
          @block_1_id,
          @base_us,
          @base_us + 120_000_000,
          :present,
          :verified
        ),
        playable_entry(
          @entry_2_id,
          @block_2_id,
          @base_us + 180_000_000,
          @base_us + 300_000_000,
          :present,
          :not_required
        ),
        %{
          id: @quarantined_entry_id,
          recording_block_id: nil,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          timeline_start_us: @base_us + 310_000_000,
          timeline_end_us: @base_us + 360_000_000,
          local_state: :quarantined,
          archive_state: :not_required,
          quarantine_reason: :unrecoverable_journal
        }
      ]

      frames = [
        # Two adjacent person frames within 4s -> coalesced into one :person smart clip
        %{
          id: @frame_1_id,
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 1,
          timeline_ts_us: @base_us + 10_000_000,
          scene_suppressed: false,
          detections: [
            %{
              "object_class" => "person",
              "confidence" => 0.82,
              "bbox" => %{"x1" => 0.1, "y1" => 0.1, "x2" => 0.4, "y2" => 0.8},
              "dominant_colors" => ["blue"]
            }
          ]
        },
        %{
          id: @frame_2_id,
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 2,
          timeline_ts_us: @base_us + 14_000_000,
          scene_suppressed: false,
          detections: [
            %{
              "object_class" => "person",
              "confidence" => 0.95,
              "bbox" => %{"x1" => 0.15, "y1" => 0.1, "x2" => 0.45, "y2" => 0.85},
              "dominant_colors" => ["red", "blue"]
            },
            %{
              "object_class" => "car",
              "confidence" => 0.88,
              "bbox" => %{"x1" => 0.5, "y1" => 0.3, "x2" => 0.9, "y2" => 0.8},
              "dominant_colors" => ["white"]
            }
          ]
        },
        # Non-suppressed frame with empty detections -> :motion (:basic) clip
        %{
          id: @frame_3_id,
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 5,
          timeline_ts_us: @base_us + 60_000_000,
          scene_suppressed: false,
          detections: []
        },
        # Scene-suppressed frame with empty detections -> ignored
        %{
          id: @frame_4_id,
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 6,
          timeline_ts_us: @base_us + 70_000_000,
          scene_suppressed: true,
          detections: []
        },
        # Frame belonging to quarantined entry -> excluded
        %{
          id: @frame_q_id,
          catalog_entry_id: @quarantined_entry_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 1,
          timeline_ts_us: @base_us + 320_000_000,
          scene_suppressed: false,
          detections: [
            %{"object_class" => "package", "confidence" => 0.91, "dominant_colors" => []}
          ]
        }
      ]

      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, entries} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, frames} end
      }

      assert {:ok, result} =
               RecordingEventClips.list_clips(
                 @camera_id,
                 %{from_us: @base_us, to_us: @base_us + 400_000_000},
                 loaders: loaders
               )

      # Expect: 1 coalesced :person, 1 :vehicle, 1 :motion (all from entry_1),
      # and 1 :recording fallback segment for entry_2 (uncovered by detections).
      # Quarantined entry + its package frame are strictly excluded.
      assert length(result.clips) == 4

      assert RecordingEventClips.category_counts(result.clips) == %{
               all: 4,
               smart: 2,
               basic: 2,
               person: 1,
               vehicle: 1,
               animal: 0,
               package: 0,
               custom_detection: 0,
               motion: 1,
               camera_event: 0,
               recording: 1
             }

      person_clip = Enum.find(result.clips, &(&1.category == :person))
      assert person_clip.smart_type == :smart
      assert person_clip.label == "Person"
      assert person_clip.confidence == 0.95
      assert person_clip.visual_frame_id == @frame_2_id
      assert person_clip.attributes.frame_count == 2
      assert Enum.sort(person_clip.attributes.dominant_colors) == ["blue", "red"]
      assert person_clip.archive_state == :verified
      assert person_clip.thumbnail_url == nil

      vehicle_clip = Enum.find(result.clips, &(&1.category == :vehicle))
      assert vehicle_clip.smart_type == :smart
      assert vehicle_clip.confidence == 0.88
      assert vehicle_clip.attributes.dominant_colors == ["white"]

      motion_clip = Enum.find(result.clips, &(&1.category == :motion))
      assert motion_clip.smart_type == :basic
      assert motion_clip.confidence == nil

      rec_clip = Enum.find(result.clips, &(&1.category == :recording))
      assert rec_clip.id == "rec-#{@entry_2_id}"
      assert rec_clip.smart_type == :basic
      assert rec_clip.catalog_entry_id == @entry_2_id
      assert rec_clip.duration_seconds == 120
      assert rec_clip.thumbnail_url == nil

      # Ordered most-recent first
      starts = Enum.map(result.clips, & &1.start_us)
      assert starts == Enum.sort(starts, :desc)
    end

    test "supports in-memory mode and category filtering via filter_clips/2" do
      entries = [
        playable_entry(
          @entry_1_id,
          @block_1_id,
          @base_us,
          @base_us + 60_000_000,
          :present,
          :not_required
        ),
        playable_entry(
          @entry_2_id,
          @block_2_id,
          @base_us + 70_000_000,
          @base_us + 130_000_000,
          :present,
          :not_required
        )
      ]

      frames = [
        %{
          id: @frame_1_id,
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 1,
          timeline_ts_us: @base_us + 10_000_000,
          scene_suppressed: false,
          detections: [
            %{"object_class" => "dog", "confidence" => 0.9, "dominant_colors" => ["brown"]},
            %{"object_class" => "parcel", "confidence" => 0.77, "dominant_colors" => []}
          ]
        }
      ]

      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, entries} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, frames} end
      }

      {:ok, %{clips: clips}} =
        RecordingEventClips.list_clips(
          @camera_id,
          %{from_us: @base_us, to_us: @base_us + 200_000_000},
          loaders: loaders
        )

      smart_only = RecordingEventClips.filter_clips(clips, %{mode: :smart})
      assert smart_only |> Enum.map(& &1.category) |> Enum.sort() == [:animal, :package]

      basic_only = RecordingEventClips.filter_clips(clips, %{mode: :basic})
      assert Enum.map(basic_only, & &1.category) == [:recording]

      animal_only = RecordingEventClips.filter_clips(clips, %{category: "animal"})
      assert Enum.map(animal_only, & &1.category) == [:animal]
    end

    test "returns full uncapped coalesced clips so older smart clips remain countable and filterable" do
      older_entry =
        playable_entry(
          @entry_1_id,
          @block_1_id,
          @base_us,
          @base_us + 60_000_000,
          :present,
          :not_required
        )

      newer_entries =
        for idx <- 1..110 do
          start_us = @base_us + idx * 120_000_000

          playable_entry(
            Ecto.UUID.generate(),
            Ecto.UUID.generate(),
            start_us,
            start_us + 60_000_000,
            :present,
            :not_required
          )
        end

      older_person_frame = %{
        id: @frame_1_id,
        catalog_entry_id: @entry_1_id,
        camera_source_id: @camera_id,
        stream_profile_id: @profile_id,
        fragment_sequence: 1,
        timeline_ts_us: @base_us + 10_000_000,
        scene_suppressed: false,
        detections: [
          %{"object_class" => "person", "confidence" => 0.93, "dominant_colors" => ["navy"]}
        ]
      }

      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, [older_entry | newer_entries]} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, [older_person_frame]} end
      }

      window = %{from_us: @base_us, to_us: @base_us + 15_000_000_000}

      assert {:ok, %{clips: clips}} =
               RecordingEventClips.list_clips(@camera_id, window, loaders: loaders)

      assert length(clips) == 111

      counts = RecordingEventClips.category_counts(clips)
      assert counts.all == 111
      assert counts.smart == 1
      assert counts.basic == 110
      assert counts.person == 1
      assert counts.recording == 110

      smart_clips = RecordingEventClips.filter_clips(clips, %{mode: :smart})
      assert Enum.map(smart_clips, & &1.visual_frame_id) == [@frame_1_id]

      person_clips = RecordingEventClips.filter_clips(clips, %{category: :person})
      assert Enum.map(person_clips, & &1.visual_frame_id) == [@frame_1_id]
    end

    test "list_page/3 returns bounded server-side pages, clamped page numbers, full counts, and markers" do
      entries =
        for idx <- 1..30 do
          start_us = @base_us + idx * 60_000_000

          playable_entry(
            Ecto.UUID.generate(),
            Ecto.UUID.generate(),
            start_us,
            start_us + 45_000_000,
            :present,
            :verified
          )
        end

      first_entry = hd(entries)

      person_frame = %{
        id: @frame_1_id,
        catalog_entry_id: first_entry.id,
        camera_source_id: @camera_id,
        stream_profile_id: @profile_id,
        fragment_sequence: 1,
        timeline_ts_us: first_entry.timeline_start_us + 5_000_000,
        scene_suppressed: false,
        detections: [
          %{"object_class" => "person", "confidence" => 0.91, "dominant_colors" => ["black"]}
        ]
      }

      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, entries} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, [person_frame]} end
      }

      window = %{from_us: @base_us, to_us: @base_us + 3_600_000_000}

      # Default per_page is 12 -> 30 clips total -> 3 pages (12, 12, 6)
      assert {:ok, page1} = RecordingEventClips.list_page(@camera_id, window, loaders: loaders)
      assert length(page1.clips) == 12
      assert page1.total_count == 30
      assert page1.page == 1
      assert page1.per_page == 12
      assert page1.total_pages == 3
      assert page1.counts.all == 30
      assert page1.counts.smart == 1
      assert page1.counts.basic == 29
      assert page1.counts.person == 1
      assert length(page1.markers) == 1
      assert hd(page1.markers).category == :person
      assert hd(page1.markers).visual_frame_id == @frame_1_id

      # Page 3 returns remaining 6 clips
      assert {:ok, page3} =
               RecordingEventClips.list_page(@camera_id, Map.put(window, :page, 3),
                 loaders: loaders
               )

      assert length(page3.clips) == 6
      assert page3.page == 3
      assert page3.total_pages == 3

      # Out-of-bounds page clamps to total_pages; per_page caps at 48
      assert {:ok, clamped} =
               RecordingEventClips.list_page(
                 @camera_id,
                 Map.merge(window, %{page: 99, per_page: 200}),
                 loaders: loaders
               )

      assert clamped.per_page == 48
      assert clamped.page == 1
      assert clamped.total_pages == 1
      assert length(clamped.clips) == 30

      # Filtered smart page preserves full window counts while slicing filtered results
      assert {:ok, smart_page} =
               RecordingEventClips.list_page(
                 @camera_id,
                 Map.merge(window, %{mode: :smart, page: 1, per_page: 12}),
                 loaders: loaders
               )

      assert smart_page.total_count == 1
      assert smart_page.total_pages == 1
      assert smart_page.counts.all == 30
      assert smart_page.counts.smart == 1
      assert Enum.map(smart_page.clips, & &1.category) == [:person]
    end

    test "uses a provider thumbnail URL or the block thumbnail, never loading bytea blobs" do
      entries = [
        @entry_1_id
        |> playable_entry(
          @block_1_id,
          @base_us,
          @base_us + 120_000_000,
          :present,
          :verified
        )
        |> Map.put(:has_thumbnail, true),
        @entry_2_id
        |> playable_entry(
          @block_2_id,
          @base_us + 180_000_000,
          @base_us + 300_000_000,
          :present,
          :not_required
        )
        |> Map.put(:has_thumbnail, true)
      ]

      frames = [
        # Frame with a provider-supplied thumbnail URL -> uses it
        %{
          id: @frame_1_id,
          thumbnail_url: "/vantage/thumbnails/#{@frame_1_id}.jpg",
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 1,
          timeline_ts_us: @base_us + 10_000_000,
          scene_suppressed: false,
          has_thumbnail: true,
          detections: [
            %{"object_class" => "person", "confidence" => 0.92, "dominant_colors" => []}
          ]
        },
        # Frame without a provider thumbnail -> falls back to parent block URL
        %{
          id: @frame_3_id,
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 5,
          timeline_ts_us: @base_us + 60_000_000,
          scene_suppressed: false,
          has_thumbnail: false,
          detections: []
        }
      ]

      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, entries} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, frames} end
      }

      assert {:ok, %{clips: clips}} =
               RecordingEventClips.list_clips(
                 @camera_id,
                 %{from_us: @base_us, to_us: @base_us + 400_000_000},
                 loaders: loaders
               )

      person_clip = Enum.find(clips, &(&1.category == :person))

      assert person_clip.thumbnail_url == "/vantage/thumbnails/#{@frame_1_id}.jpg"

      motion_clip = Enum.find(clips, &(&1.category == :motion))

      assert motion_clip.thumbnail_url ==
               "/api/cameras/#{@camera_id}/timeline/thumbnails/block/#{@entry_1_id}.jpg"

      rec_clip = Enum.find(clips, &(&1.category == :recording))

      assert rec_clip.thumbnail_url ==
               "/api/cameras/#{@camera_id}/timeline/thumbnails/block/#{@entry_2_id}.jpg"
    end
  end

  describe "authorization and validation" do
    test "rejects unauthorized actors and allows recordings viewers" do
      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, []} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, []} end
      }

      params = %{from_us: @base_us, to_us: @base_us + 60_000_000}

      # No user id, so there are no stored grants to look up.
      denied_actor = %{
        role: :viewer,
        permissions: MapSet.new(["devices.view"])
      }

      assert {:error, %Forbidden{}} =
               RecordingEventClips.list_clips(@camera_id, params,
                 actor: denied_actor,
                 loaders: loaders
               )

      assert {:error, %Forbidden{}} =
               RecordingEventClips.list_clips(@camera_id, params,
                 actor: nil,
                 loaders: loaders
               )

      allowed_actor = %{
        role: :viewer,
        permissions: MapSet.new(["devices.cameras.recordings.view"])
      }

      assert {:ok, %{clips: []}} =
               RecordingEventClips.list_clips(@camera_id, params,
                 actor: allowed_actor,
                 loaders: loaders
               )
    end

    test "validates camera UUID, stream profile UUID, and canonical window params" do
      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, []} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, []} end
      }

      assert {:error, :invalid_camera_source_id} =
               RecordingEventClips.list_clips("not-a-uuid", %{from_us: 1, to_us: 2},
                 loaders: loaders
               )

      assert {:error, :invalid_stream_profile_id} =
               RecordingEventClips.list_clips(
                 @camera_id,
                 %{from_us: 1, to_us: 2, stream_profile_id: "not-a-uuid"},
                 loaders: loaders
               )

      assert {:error, :invalid_timeline_window} =
               RecordingEventClips.list_clips(@camera_id, %{from_us: 100, to_us: 100},
                 loaders: loaders
               )

      assert {:error, :invalid_timeline_window} =
               RecordingEventClips.list_clips(@camera_id, %{from: 1, to: 2}, loaders: loaders)

      assert {:error, :timeline_window_too_large} =
               RecordingEventClips.list_clips(
                 @camera_id,
                 %{from_us: 0, to_us: 32 * 86_400 * 1_000_000},
                 loaders: loaders
               )
    end

    test "projects MQTT events and custom Vantage SDK PPE detections onto timeline clips, coalesces bursts, and filters muted labels and severity" do
      entry_1 =
        playable_entry(
          @entry_1_id,
          @block_1_id,
          @base_us,
          @base_us + 180_000_000,
          :present,
          :verified
        )

      frames = [
        %{
          id: @frame_1_id,
          catalog_entry_id: @entry_1_id,
          camera_source_id: @camera_id,
          stream_profile_id: @profile_id,
          fragment_sequence: 1,
          timeline_ts_us: @base_us + 10_000_000,
          scene_suppressed: false,
          detections: [%{"object_class" => "person", "confidence" => 0.91}]
        }
      ]

      camera_events = [
        %{
          id: "00000000-0000-0000-0000-000000000901",
          time_us: @base_us + 20_000_000,
          log_provider: "vantage-ppe-detector",
          log_name: "camera.analysis.detection",
          severity_id: 4,
          severity: "High",
          message: "Camera analysis detection: PPE Missing: Hard Hat",
          metadata: %{
            "camera_source_id" => @camera_id,
            "detection_kind" => "ppe_violation",
            "detection_label" => "PPE Missing: Hard Hat",
            "detection_confidence" => 0.94
          },
          unmapped: %{
            "detection" => %{
              "kind" => "ppe_violation",
              "label" => "PPE Missing: Hard Hat",
              "confidence" => 0.94,
              "bbox" => %{"x" => 0.4, "y" => 0.2, "w" => 0.1, "h" => 0.3},
              "attributes" => %{"zone" => "aisle-4"}
            }
          }
        },
        %{
          id: "00000000-0000-0000-0000-000000000902",
          time_us: @base_us + 30_000_000,
          log_provider: "axis-camera",
          log_name: "mqtt_events",
          severity_id: 2,
          severity: "Low",
          message: "AXIS event: tns1:VideoSource/MotionAlarm",
          metadata: %{"axis_topic" => "tns1:VideoSource/MotionAlarm"},
          unmapped: %{}
        },
        # Burst within 15s of the first MotionAlarm -> coalesces into one span (occurrence_count: 2)
        %{
          id: "00000000-0000-0000-0000-000000000903",
          time_us: @base_us + 36_000_000,
          log_provider: "axis-camera",
          log_name: "mqtt_events",
          severity_id: 2,
          severity: "Low",
          message: "AXIS event: tns1:VideoSource/MotionAlarm",
          metadata: %{"axis_topic" => "tns1:VideoSource/MotionAlarm"},
          unmapped: %{}
        }
      ]

      loaders = %{
        catalog_loader: fn _cam, _prof, _from, _to -> {:ok, [entry_1]} end,
        visual_frames_loader: fn _cam, _prof, _from, _to -> {:ok, frames} end,
        camera_events_loader: fn _cam, _from, _to -> {:ok, camera_events} end
      }

      {:ok, page} =
        RecordingEventClips.list_page(
          @camera_id,
          %{from_us: @base_us, to_us: @base_us + 180_000_000},
          loaders: loaders
        )

      assert page.counts.person == 1
      assert page.counts.custom_detection == 1
      assert page.counts.camera_event == 1
      assert page.source_counts.vantage_sdk == 1
      assert page.source_counts.mqtt == 1
      assert page.source_counts.visual_ai == 1

      ppe_clip = Enum.find(page.clips, &(&1.category == :custom_detection))
      assert ppe_clip.label == "PPE Missing: Hard Hat"
      assert ppe_clip.label_key == "ppe_missing_hard_hat"
      assert ppe_clip.source_kind == :vantage_sdk
      assert ppe_clip.event_id == "00000000-0000-0000-0000-000000000901"
      assert ppe_clip.bbox == %{"x" => 0.4, "y" => 0.2, "w" => 0.1, "h" => 0.3}

      mqtt_clip = Enum.find(page.clips, &(&1.source_kind == :mqtt))
      assert mqtt_clip.label == "MotionAlarm"
      assert mqtt_clip.occurrence_count == 2

      # Muting "person" removes person from BOTH clips and rail markers while preserving facets
      {:ok, muted_page} =
        RecordingEventClips.list_page(
          @camera_id,
          %{from_us: @base_us, to_us: @base_us + 180_000_000, muted_labels: "person"},
          loaders: loaders
        )

      refute Enum.any?(muted_page.clips, &(&1.label_key == "person"))
      refute Enum.any?(muted_page.markers, &(&1.label_key == "person"))
      assert Enum.any?(muted_page.clips, &(&1.label_key == "ppe_missing_hard_hat"))
      assert Enum.any?(muted_page.label_counts, &(&1.label_key == "person"))

      # High severity threshold isolates PPE alert from low-severity motion & visual AI
      {:ok, high_sev_page} =
        RecordingEventClips.list_page(
          @camera_id,
          %{from_us: @base_us, to_us: @base_us + 180_000_000, min_severity: 4},
          loaders: loaders
        )

      assert Enum.map(high_sev_page.clips, & &1.label_key) == ["ppe_missing_hard_hat"]
      assert Enum.map(high_sev_page.markers, & &1.label_key) == ["ppe_missing_hard_hat"]
    end

    test "TimelineEventLoader routes exclusively to StarRocks when enabled and CNPG when disabled" do
      from_us = @base_us
      to_us = @base_us + 60_000_000

      row = [
        "00000000-0000-0000-0000-000000000910",
        ~U[2026-08-30 18:00:30Z],
        "axis-camera",
        "mqtt_events",
        2,
        "Low",
        "AXIS event: tns1:VideoSource/MotionAlarm",
        %{"axis_topic" => "tns1:VideoSource/MotionAlarm"},
        %{},
        %{"uid" => "sr:cam-01"}
      ]

      {:ok, sr_events} =
        TimelineEventLoader.load_window(@camera_id, from_us, to_us,
          device_uid: "sr:cam-01",
          starrocks_enabled?: true,
          starrocks_query_fn: fn sql ->
            assert sql =~ "FROM events"
            assert sql =~ "NOT LIKE 'camera.relay.%'"
            assert sql =~ "GET_JSON_STRING(device, '$.uid') = 'sr:cam-01'"
            {:ok, %{rows: [row]}}
          end,
          cnpg_query_fn: fn _sql, _params ->
            flunk("must not query CNPG when StarRocks is enabled")
          end
        )

      assert [%{id: "00000000-0000-0000-0000-000000000910", log_name: "mqtt_events"}] = sr_events

      {:ok, cnpg_events} =
        TimelineEventLoader.load_window(@camera_id, from_us, to_us,
          device_uid: "sr:cam-01",
          starrocks_enabled?: false,
          starrocks_query_fn: fn _sql -> flunk("must not query StarRocks when disabled") end,
          cnpg_query_fn: fn sql, params ->
            assert sql =~ "FROM platform.ocsf_events"
            assert sql =~ "NOT LIKE 'camera.relay.%'"
            assert "sr:cam-01" in params
            {:ok, %{rows: [row]}}
          end
        )

      assert [%{id: "00000000-0000-0000-0000-000000000910", log_name: "mqtt_events"}] =
               cnpg_events
    end

    test "TimelineVisibility normalizes per-camera defaults and InventoryIngestor preserves them" do
      prefs =
        TimelineVisibility.normalize(%{
          "muted_labels" => "Person, motion, person",
          "muted_sources" => ["mqtt", "invalid_source"],
          "min_severity" => "3"
        })

      assert prefs == %{
               muted_labels: ["person", "motion"],
               muted_sources: ["mqtt"],
               min_severity: 3
             }

      merged =
        InventoryIngestor.merge_local_source_metadata(
          %{"timeline_visibility" => TimelineVisibility.to_metadata_value(prefs)},
          %{"camera_host" => "192.0.2.10"}
        )

      assert merged["camera_host"] == "192.0.2.10"

      assert merged["timeline_visibility"] == %{
               "muted_labels" => ["person", "motion"],
               "muted_sources" => ["mqtt"],
               "min_severity" => 3
             }
    end

    test "AnalysisResultIngestor accepts documented PPE payload and RecordingEventClips retains nil/string confidence custom detections" do
      captured = self()

      payload = %{
        "schema" => "camera_analysis_result.v1",
        "relay_session_id" => "relay-session-01",
        "branch_id" => "ppe-compliance-branch-1",
        "camera_source_id" => @camera_id,
        "camera_device_uid" => "sr:synthetic-cam-warehouse-01",
        "worker_id" => "ppe-compliance-worker-1",
        "observed_at" => "2026-08-30T18:01:04Z",
        "detection" => %{
          "kind" => "ppe_violation",
          "label" => "PPE Missing: Hard Hat",
          "confidence" => 0.94,
          "severity_id" => 4,
          "bbox" => [0.22, 0.14, 0.39, 0.61],
          "attributes" => %{"zone" => "warehouse-aisle-3"}
        }
      }

      assert :ok =
               AnalysisResultIngestor.ingest(payload,
                 publish_event: fn attrs ->
                   send(captured, {:ocsf_event, attrs})
                   {:ok, attrs}
                 end
               )

      assert_receive {:ocsf_event, attrs}
      assert attrs.severity_id == 4
      assert attrs.severity == "High"
      assert DateTime.compare(attrs.time, ~U[2026-08-30 18:01:04Z]) == :eq
      assert attrs.unmapped["detection"]["bbox"] == [0.22, 0.14, 0.39, 0.61]

      nil_conf_event = %{
        id: "00000000-0000-0000-0000-000000000950",
        time_us: @base_us + 20_000_000,
        log_provider: "ppe-compliance-worker-1",
        log_name: "camera.analysis.detection",
        severity_id: 4,
        message: "Camera analysis detection: PPE Missing: Vest",
        metadata: %{
          "camera_source_id" => @camera_id,
          "detection_kind" => "ppe_violation",
          "detection_label" => "PPE Missing: Vest",
          "detection_confidence" => nil
        },
        unmapped: %{}
      }

      str_conf_event = %{
        id: "00000000-0000-0000-0000-000000000951",
        time_us: @base_us + 40_000_000,
        log_provider: "ppe-compliance-worker-1",
        log_name: "camera.analysis.detection",
        severity_id: 3,
        message: "Camera analysis detection: Forklift Zone",
        metadata: %{
          "camera_source_id" => @camera_id,
          "detection_kind" => "zone_alert",
          "detection_label" => "Forklift Zone",
          "detection_confidence" => "0.88"
        },
        unmapped: %{}
      }

      {:ok, page} =
        RecordingEventClips.list_page(
          @camera_id,
          %{from_us: @base_us, to_us: @base_us + 120_000_000, min_confidence: 0.5},
          loaders: %{
            catalog_loader: fn _, _, _, _ -> {:ok, []} end,
            visual_frames_loader: fn _, _, _, _ -> {:ok, []} end,
            camera_events_loader: fn _, _, _ -> {:ok, [nil_conf_event, str_conf_event]} end
          }
        )

      labels = Enum.map(page.clips, & &1.label)
      assert "PPE Missing: Vest" in labels
      assert "Forklift Zone" in labels
      forklift = Enum.find(page.clips, &(&1.label == "Forklift Zone"))
      assert forklift.confidence == 0.88
    end
  end

  defp playable_entry(id, block_id, start_us, end_us, local_state, archive_state) do
    %{
      id: id,
      recording_block_id: block_id,
      camera_source_id: @camera_id,
      stream_profile_id: @profile_id,
      timeline_start_us: start_us,
      timeline_end_us: end_us,
      local_state: local_state,
      archive_state: archive_state,
      quarantine_reason: nil,
      fragment_count: 10
    }
  end
end
