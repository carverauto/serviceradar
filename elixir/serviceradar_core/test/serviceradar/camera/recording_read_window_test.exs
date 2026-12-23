defmodule ServiceRadar.Camera.RecordingReadWindowTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.RecordingTimeline

  @camera_id "00000000-0000-4000-8000-000000000901"
  @profile_id "00000000-0000-4000-8000-000000000902"
  @entry_id "00000000-0000-4000-8000-000000000941"
  @start_us 1_781_258_400_000_000
  @end_us @start_us + 4_000_000

  test "a read limited to a window reaches only the blocks a playlist for it can list" do
    for {window, stream_profile_id} <- [
          {{@start_us, @end_us}, nil},
          {{@start_us, @end_us}, @profile_id},
          {{@start_us - 60_000_000, @start_us + 1}, nil},
          {{@end_us - 1, @end_us + 60_000_000}, nil}
        ] do
      assert {:ok, [%{copy: :local}]} = read(window, stream_profile_id)
    end

    for {window, stream_profile_id} <- [
          {{@start_us - 60_000_000, @start_us}, nil},
          {{@end_us, @end_us + 60_000_000}, nil},
          {{@start_us, @end_us}, "00000000-0000-4000-8000-000000000903"}
        ] do
      assert read(window, stream_profile_id) == {:error, :outside_window}
    end
  end

  test "a read limited to a window does not tell which other blocks exist" do
    window = {@start_us, @end_us}
    other_camera = %{entry() | camera_source_id: "00000000-0000-4000-8000-000000000905"}

    for entry <- [nil, other_camera] do
      assert read(window, nil, entry) == {:error, :outside_window}
    end
  end

  defp read({from_us, to_us}, stream_profile_id, entry \\ entry()) do
    RecordingTimeline.resolve_read_plans(@camera_id, @entry_id, {:fragment, 0}, :local,
      within: %{from_us: from_us, to_us: to_us, stream_profile_id: stream_profile_id},
      loaders: %{entry_loader: fn @entry_id -> {:ok, entry} end}
    )
  end

  defp entry do
    sha256 = String.duplicate("a", 64)

    %{
      id: @entry_id,
      recording_block_id: "00000000-0000-4000-8000-000000000951",
      camera_source_id: @camera_id,
      stream_profile_id: @profile_id,
      storage_id: "00000000-0000-4000-8000-000000000904",
      block_key: String.duplicate("b", 64),
      timeline_start_us: @start_us,
      timeline_end_us: @end_us,
      local_state: :present,
      archive_state: :not_required,
      frozen_descriptor: %{
        "version" => 1,
        "init" => %{"length" => 512, "sha256" => sha256},
        "media" => %{"length" => 4_096, "sha256" => sha256},
        "fragments" => [
          %{
            "sequence" => 0,
            "offset" => 0,
            "length" => 4_096,
            "start_ns" => 0,
            "duration_ns" => 4_000_000_000,
            "sha256" => sha256
          }
        ]
      }
    }
  end
end
