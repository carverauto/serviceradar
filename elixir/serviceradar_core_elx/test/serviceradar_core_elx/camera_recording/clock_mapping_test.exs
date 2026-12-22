defmodule ServiceRadarCoreElx.CameraRecording.ClockMappingTest do
  use ExUnit.Case, async: true

  alias ServiceRadarCoreElx.CameraRecording.ClockMapping
  alias ServiceRadarCoreElx.CameraRecording.ContinuousRecorder
  alias ServiceRadarCoreElx.CameraRecording.NVRRegistration

  @storage_id "11111111-1111-4111-8111-111111111111"
  @generation "22222222-2222-4222-8222-222222222222"

  describe "ClockMapping.from_unit/2" do
    test "returns bounded utc_mapping when unit carries plausible camera UTC" do
      admitted_at_us = 1_766_365_200_100_000

      unit = %{
        pts: 90_000,
        admitted_at_us: admitted_at_us,
        camera_utc_usec: admitted_at_us - 45_000,
        camera_utc_uncertainty_usec: 55_000
      }

      assert ClockMapping.from_unit(unit) == %{
               "origin_media_ticks" => 90_000,
               "origin_utc_usec" => admitted_at_us - 45_000,
               "uncertainty_usec" => 55_000
             }
    end

    test "falls back to unknown when camera UTC is absent, skewed, or too uncertain" do
      admitted_at_us = 1_766_365_200_100_000

      assert ClockMapping.from_unit(%{pts: 90_000, admitted_at_us: admitted_at_us}) == "unknown"

      assert ClockMapping.from_unit(%{
               pts: 90_000,
               admitted_at_us: admitted_at_us,
               camera_utc_usec: admitted_at_us - 120_000_000,
               camera_utc_uncertainty_usec: 55_000
             }) == "unknown"

      assert ClockMapping.from_unit(%{
               pts: 90_000,
               admitted_at_us: admitted_at_us,
               camera_utc_usec: admitted_at_us - 10_000,
               camera_utc_uncertainty_usec: 750_000
             }) == "unknown"
    end
  end

  describe "NVRRegistration.wire_header/3" do
    test "keeps 5-key header for unknown utc_mapping and adds optional 6th key for bounded mapping" do
      base_block = %{
        camera_source_id: "33333333-3333-4333-8333-333333333333",
        stream_profile_id: "44444444-4444-4444-8444-444444444444",
        recorder_epoch: 1,
        block_sequence: 7,
        clock: %{
          "clock_epoch" => "run-1",
          "timebase" => 90_000,
          "dts_source" => "pts_no_reordering",
          "utc_mapping" => "unknown"
        }
      }

      unknown_header = NVRRegistration.wire_header(@storage_id, @generation, base_block)
      assert map_size(unknown_header) == 5
      refute Map.has_key?(unknown_header, "utc_mapping")

      mapping = %{
        "origin_media_ticks" => 90_000,
        "origin_utc_usec" => 1_766_365_200_000_000,
        "uncertainty_usec" => 52_000
      }

      bounded_block = put_in(base_block.clock["utc_mapping"], mapping)
      bounded_header = NVRRegistration.wire_header(@storage_id, @generation, bounded_block)
      assert map_size(bounded_header) == 6
      assert bounded_header["utc_mapping"] == mapping
    end
  end

  describe "ContinuousRecorder.compute_time_basis_and_anchor/2" do
    test "catalogs camera_reported blocks with uncertainty and keeps unmapped blocks received" do
      base_state = %{
        run_id: "run-utc-1",
        anchor_id: nil,
        anchor_pts: nil,
        anchor_utc_us: nil,
        anchor_time_basis: nil,
        drift_threshold_us: 2_000_000
      }

      admitted_1 = 1_766_365_200_100_000
      camera_utc_1 = 1_766_365_200_020_000

      block_1 = %{
        record: %{
          block_sequence: 0,
          clock: %{
            "clock_epoch" => "run-utc-1",
            "timebase" => 90_000,
            "dts_source" => "pts_no_reordering",
            "utc_mapping" => %{
              "origin_media_ticks" => 90_000,
              "origin_utc_usec" => camera_utc_1,
              "uncertainty_usec" => 52_000
            }
          }
        },
        first_pts: 90_000,
        first_admitted_at_us: admitted_1,
        contiguous_with_previous: false
      }

      {attrs_1, state_1} = ContinuousRecorder.compute_time_basis_and_anchor(base_state, block_1)
      assert attrs_1.time_basis == :camera_reported
      assert attrs_1.time_uncertainty_us == 52_000
      assert attrs_1.timeline_start_us == camera_utc_1
      assert state_1.anchor_time_basis == :camera_reported

      # Unmapped follow-up block transitions cleanly back to :received with reanchor and no uncertainty.
      admitted_2 = admitted_1 + 10_000_000

      block_2 = %{
        record: %{
          block_sequence: 1,
          clock: %{
            "clock_epoch" => "run-utc-1",
            "timebase" => 90_000,
            "dts_source" => "pts_no_reordering",
            "utc_mapping" => "unknown"
          }
        },
        first_pts: 990_000,
        first_admitted_at_us: admitted_2,
        contiguous_with_previous: true
      }

      {attrs_2, state_2} = ContinuousRecorder.compute_time_basis_and_anchor(state_1, block_2)
      assert attrs_2.time_basis == :received
      refute Map.has_key?(attrs_2, :time_uncertainty_us)
      assert attrs_2.timeline_start_us == admitted_2
      assert attrs_2.reanchored == true
      assert state_2.anchor_time_basis == :received
    end
  end
end
