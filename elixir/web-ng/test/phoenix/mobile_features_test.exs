defmodule ServiceRadarWebNGWeb.MobileFeaturesTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.MobileFeatures

  @moduletag :db_free

  @everything ~w(
    analytics.view devices.view devices.cameras.view devices.cameras.recordings.view
    observability.logs.view observability.netflow.view
  )

  setup do
    starrocks = Application.fetch_env(:serviceradar_core, StarRocks)
    webrtc = Application.fetch_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled)

    on_exit(fn ->
      restore(:serviceradar_core, StarRocks, starrocks)
      restore(:serviceradar_web_ng, :camera_relay_webrtc_enabled, webrtc)
    end)
  end

  test "a complete installation offers everything to a user with every permission" do
    install(starrocks: true, webrtc: true)

    assert Enum.all?(reasons(@everything), fn {_id, reason} -> reason == :available end)
  end

  test "what the installation lacks is named, and the rest stays available" do
    install(starrocks: false, webrtc: false)
    reasons = reasons(@everything)

    assert %{"flows" => "starrocks_required", "camera_live_view" => "webrtc_disabled"} = reasons
    # Recordings and stills need no WebRTC.
    assert %{"cameras" => :available, "observability" => :available} = reasons
  end

  test "a missing permission is reported as such, whatever the installation provides" do
    for provided? <- [true, false] do
      install(starrocks: provided?, webrtc: provided?)

      assert Enum.all?(reasons([]), fn {_id, reason} -> reason == "permission_required" end)
    end
  end

  test "each area needs its own permission" do
    install(starrocks: true, webrtc: true)

    assert available(~w(analytics.view)) == ["dashboards"]
    assert available(~w(devices.view)) == ["devices"]
    assert available(~w(observability.alerts.view)) == ["observability"]
    assert available(~w(observability.netflow.view)) == ["flows"]
    assert available(~w(devices.view devices.cameras.view)) == ["camera_live_view", "cameras", "devices"]
    assert available(~w(devices.view devices.cameras.recordings.view)) == ["cameras", "devices"]
    # Cameras are read through the device inventory.
    assert available(~w(devices.cameras.view devices.cameras.recordings.view)) == []
  end

  defp install(starrocks: starrocks?, webrtc: webrtc?) do
    Application.put_env(:serviceradar_core, StarRocks, enabled: starrocks?)
    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled, webrtc?)
  end

  defp reasons(permissions) do
    %{id: "synthetic-user", email: "user@example.com"}
    |> Scope.for_user(permissions: MapSet.new(permissions))
    |> MobileFeatures.list()
    |> Map.new(fn
      %{id: id, available: true, reason: nil} -> {id, :available}
      %{id: id, available: false, reason: reason} when is_binary(reason) -> {id, reason}
    end)
  end

  defp available(permissions),
    do:
      (
        for_result = for({id, :available} <- reasons(permissions), do: id)
        Enum.sort(for_result)
      )

  defp restore(app, key, {:ok, value}), do: Application.put_env(app, key, value)
  defp restore(app, key, :error), do: Application.delete_env(app, key)
end
