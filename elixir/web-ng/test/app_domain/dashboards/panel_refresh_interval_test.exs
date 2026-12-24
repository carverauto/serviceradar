defmodule ServiceRadarWebNG.Dashboards.PanelRefreshIntervalTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.PanelRefreshInterval

  @moduletag :db_free

  test "a stored value that is too low, too high or no interval does not break a panel" do
    interval = fn stored ->
      PanelRefreshInterval.for_panel(%{visual_type: :table, refresh_interval_seconds: stored})
    end

    assert Enum.map([1, 4, 5, 60, 90_000], interval) == [5, 5, 5, 60, 86_400]
    assert Enum.map([0, -3, nil, 2.5, "60"], interval) == [0, 0, 0, 0, 0]
    assert PanelRefreshInterval.for_panel(%{visual_type: :table}) == 0
  end

  test "a new value is 0 or from 5 seconds to a day" do
    for value <- [0, 5, 86_400], do: assert(PanelRefreshInterval.validate(value) == :ok)

    for value <- [-1, 1, 4, 86_401, "2.5", "soon"] do
      assert PanelRefreshInterval.validate(value) == {:error, {:invalid_refresh_interval_seconds, value, 5, 86_400}}
    end
  end
end
