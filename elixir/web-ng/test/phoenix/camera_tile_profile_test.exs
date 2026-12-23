defmodule ServiceRadarWebNGWeb.CameraTileProfileTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.CameraTileProfile

  @moduletag :db_free

  @low %{id: "low", profile_name: "Low", relay_eligible: true, metadata: %{"width" => 640, "height" => 360}}
  @medium %{id: "medium", profile_name: "Medium", relay_eligible: true, metadata: %{"width" => 1280, "height" => 720}}
  @high %{id: "high", profile_name: "High", relay_eligible: true, metadata: %{"width" => 1920, "height" => 1080}}

  test "chooses the smallest relay-eligible profile that fills the tile" do
    profiles = [@high, @low, @medium]

    for {tile, expected} <- [
          {{320, 180}, "low"},
          {{640, 360}, "low"},
          {{641, 361}, "medium"},
          # The picture is letterboxed to 640x360 in a tall tile.
          {{640, 900}, "low"},
          {{3840, 2160}, "high"}
        ] do
      assert %{id: ^expected} = CameraTileProfile.choose(profiles, tile(tile))
    end

    ineligible = %{@low | relay_eligible: false}
    assert %{id: "medium"} = CameraTileProfile.choose([ineligible, @medium, @high], tile({320, 180}))
  end

  test "goes by name when no profile has a known resolution" do
    unsized = Enum.map([@high, @low], &%{&1 | metadata: %{}})

    assert %{id: "low"} = CameraTileProfile.choose(unsized, tile({1920, 1080}))
    assert CameraTileProfile.choose([], tile({320, 180})) == nil
  end

  defp tile({width, height}), do: %{width: width, height: height}
end
