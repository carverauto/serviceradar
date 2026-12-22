defmodule ServiceRadar.Camera.StreamFiguresTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.StreamFigures
  alias ServiceRadar.Camera.StreamProfile

  test "reads picture size and bits per second as UniFi Protect reports them" do
    profile = %StreamProfile{
      metadata: %{"width" => 2_688, "height" => 1_512, "fps" => 24, "bitrate" => 4_000_000}
    }

    assert StreamFigures.read(profile) == %{
             width: 2_688,
             height: 1_512,
             pixels: 2_688 * 1_512,
             bitrate_bps: 4_000_000,
             bitrate_basis: :nominal
           }

    # The recording estimates use the same reading.
    assert %{bitrate_bps: 4_000_000, basis: :nominal} =
             CameraRecordingPolicies.profile_estimate(profile)
  end

  test "a measured bitrate wins over the reported one" do
    metadata = %{"bitrate" => 4_000_000, "observed_bitrate_kbps" => 2_500}

    assert %{bitrate_bps: 2_500_000, bitrate_basis: :observed} =
             StreamFigures.read(%{metadata: metadata})
  end

  test "zero and missing figures are unknown, never zero" do
    assert StreamFigures.read(%{metadata: %{"width" => 1_920, "height" => 0, "bitrate" => 0}}) ==
             %{
               width: 1_920,
               height: nil,
               pixels: nil,
               bitrate_bps: nil,
               bitrate_basis: :unknown
             }
  end
end
