defmodule ServiceRadar.Camera.ArchiveCapacityAlertsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.ArchiveCapacityAlerts

  @gb 1_000_000_000

  # 100 GB a day into 2,500 GB: low water is 2,000 GB, which is 20 days.
  test "says how long footage lasts when the space cannot hold the chosen days" do
    assert %{
             "severity" => "warning",
             "configured_days" => 90,
             "effective_days" => 20,
             "message" => message
           } = alerts(rates: [rate(100, 90)])["object_capacity_binds"]

    assert message =~ "kept 90 days"
    assert message =~ "holds about 20 days"
    assert message =~ "overwritten early"

    assert alerts(rates: [rate(100, 20)]) == %{}
    # "unlimited" asks for as much as fits, so it cannot fall short.
    assert alerts(rates: [rate(100, :unlimited)]) == %{}
    # Nor can it when the plan caps it at 90 days.
    assert alerts(rates: [%{rate(100, 90) | configured_days: :unlimited}]) == %{}
  end

  test "reports the camera that falls furthest short" do
    assert %{"configured_days" => 365} =
             alerts(rates: [rate(50, 30), rate(50, 365), rate(50, 90)])["object_capacity_binds"]
  end

  test "a nearly full archive is an alert only when nothing is overwritten" do
    nearly_full = [stored: 2_300, rates: [rate(100, 20)]]

    assert alerts(nearly_full) == %{}

    for opts <- [[policy: :stop_archiving], [overwrites?: false]] do
      alerts = alerts(opts ++ [overwrites?: false] ++ nearly_full)
      assert %{"severity" => "critical", "used_percent" => 92} = alerts["object_used_percent"]
    end

    # 200 GB left at 100 GB a day.
    assert %{"severity" => "warning", "days" => 2} =
             alerts([policy: :stop_archiving, overwrites?: false] ++ nearly_full)[
               "object_days_to_capacity"
             ]
  end

  test "says that nothing is overwritten while the delete credential is missing" do
    assert %{"message" => message} =
             alerts(overwrites?: false, rates: [rate(100, 90)])["object_capacity_binds"]

    assert message =~ "No delete credential is set"
    refute message =~ "overwritten early"
  end

  test "held footage that fills the archive is critical" do
    alerts = alerts(stored: 2_400, pinned: 2_260)

    assert %{"severity" => "critical"} = alerts["object_held_exceeds"]
    assert %{"severity" => "critical"} = alerts["object_archive_paused_capacity"]
  end

  test "uploads are reported as paused once a full-size block no longer fits" do
    mib = 1024 * 1024

    for {free, paused?} <- [{16 * mib, false}, {16 * mib - 1, true}] do
      figures =
        put_in(
          figures(policy: :stop_archiving, overwrites?: false),
          [:usage, :stored_bytes],
          2_500 * @gb - free
        )

      names =
        for %{name: name, healthy?: false} <- ArchiveCapacityAlerts.evaluate(figures), do: name

      assert "object_archive_paused_capacity" in names == paused?
    end
  end

  test "an archive without a limit clears the space alerts but not the others" do
    names =
      for %{name: name, healthy?: true} <-
            ArchiveCapacityAlerts.evaluate(%{figures(missing: 1) | budget: nil}),
          do: name

    assert "object_capacity_binds" in names
    assert "object_archive_paused_capacity" in names
    refute "archive_missing" in names
  end

  test "usage above the plan is an alert only when the plan meters it" do
    assert %{"allocation_bytes" => _} =
             alerts(stored: 1_200, allocation: 1_000)["object_overage_active"]

    assert alerts(stored: 1_200) == %{}
  end

  defp alerts(opts) do
    for %{name: name, healthy?: false, metadata: metadata} <-
          ArchiveCapacityAlerts.evaluate(figures(opts)),
        into: %{},
        do: {name, metadata}
  end

  defp rate(gb_per_day, days),
    do: %{rate_bytes_per_day: gb_per_day * @gb, retention_days: days, configured_days: days}

  defp figures(opts) do
    allocation = opts[:allocation]

    %{
      budget: %{
        limit_bytes: 2_500 * @gb,
        high_water_bytes: 2_250 * @gb,
        low_water_bytes: 2_000 * @gb,
        high_water_percent: 90,
        low_water_percent: 80,
        policy: Keyword.get(opts, :policy, :reap_oldest),
        settings_revision: "default"
      },
      usage: %{
        stored_bytes: Keyword.get(opts, :stored, 0) * @gb,
        pinned_bytes: Keyword.get(opts, :pinned, 0) * @gb,
        queued_bytes: 0,
        pinned_7d_bytes: 0,
        cameras: []
      },
      rates: Keyword.get(opts, :rates, []),
      overwrites?: Keyword.get(opts, :overwrites?, true),
      allocation_bytes: allocation && allocation * @gb,
      missing: Keyword.get(opts, :missing, 0),
      held_missing: 0,
      delete_blocked: 0
    }
  end
end
