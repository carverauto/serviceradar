defmodule ServiceRadarCoreElx.CameraRecording.ArchiveTotalsRecountJobTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadarCoreElx.CameraRecording.ArchiveTotalsRecountJob

  @now ~U[2026-12-22 02:27:00.000000Z]
  @binding_id "00000000-0000-4000-8000-000000000031"
  @right {"00000000-0000-4000-8000-000000000051", "00000000-0000-4000-8000-000000000061"}
  @wrong {"00000000-0000-4000-8000-000000000052", "00000000-0000-4000-8000-000000000062"}
  @broken {"00000000-0000-4000-8000-000000000053", "00000000-0000-4000-8000-000000000063"}

  defmodule Totals do
    @moduledoc false
    # Stands in for the database. The recount itself is tested against PostgreSQL in
    # serviceradar_core.

    def streams, do: {:ok, Process.get(:streams)}
    def recount_uncataloged, do: {:ok, []}

    def recount({"00000000-0000-4000-8000-000000000051", _profile}), do: {:ok, []}
    def recount({"00000000-0000-4000-8000-000000000053", _profile}), do: {:error, :example_outage}

    def recount({"00000000-0000-4000-8000-000000000052", _profile}) do
      {:ok, [%{archive_binding_id: "00000000-0000-4000-8000-000000000031", bytes: -1_000, objects: -3, copies: -1}]}
    end

    def prune_hours(now) do
      send(self(), {:pruned, now})
      :ok
    end
  end

  test "reports only the streams it had to correct, then deletes old hours" do
    assert {:ok, log} = run([@right, @wrong])

    {camera, profile} = @wrong
    assert log =~ "Corrected the archive total of camera #{camera} by -1000 bytes"

    assert_received {:published, %{status_code: "camera_archive_totals_corrected", metadata: metadata}}

    assert metadata == %{
             "archive_binding_id" => @binding_id,
             "camera_source_id" => camera,
             "stream_profile_id" => profile,
             "corrected_bytes" => -1_000,
             "corrected_objects" => -3,
             "corrected_copies" => -1
           }

    refute_received {:published, _event}
    assert_received {:pruned, @now}
  end

  test "a stream that cannot be counted fails the job after the earlier corrections are reported" do
    assert {{:error, :example_outage}, _log} = run([@wrong, @broken, @wrong])
    assert_received {:published, _event}
    refute_received {:published, _event}
    refute_received {:pruned, _now}
  end

  defp run(streams) do
    Process.put(:streams, streams)
    parent = self()

    with_log(fn ->
      ArchiveTotalsRecountJob.run(
        totals: Totals,
        now: @now,
        publish_event: fn event ->
          send(parent, {:published, event})
          :ok
        end
      )
    end)
  end
end
