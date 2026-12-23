defmodule ServiceRadarWebNGWeb.Settings.MobileSessionLimitsFormTest do
  @moduledoc "What the authentication settings form accepts as mobile sign-in limits."

  use ExUnit.Case, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadarWebNGWeb.Settings.AuthenticationLive.MobileSessions

  @moduletag :db_free

  test "the longest and shortest limits are accepted" do
    assert errors("1", "1", "1") == []
    assert errors("90", "365", "168") == []
  end

  test "each limit is refused outside its range, on its own field" do
    assert [{:mobile_idle_days, _}] = errors("0", "90", "24")
    assert [{:mobile_idle_days, _}] = errors("91", "365", "24")
    assert [{:mobile_absolute_days, _}] = errors("30", "0", "24")
    assert [{:mobile_absolute_days, _}] = errors("30", "366", "24")
    assert [{:mobile_unverified_sso_hours, _}] = errors("30", "90", "0")
    assert [{:mobile_unverified_sso_hours, _}] = errors("30", "90", "169")
  end

  test "no limit may outlast the total limit" do
    assert [{:mobile_idle_days, _}] = errors("8", "7", "24")
    assert [{:mobile_unverified_sso_hours, _}] = errors("1", "1", "25")
    assert errors("7", "7", "24") == []
  end

  test "text that is not a whole number is refused" do
    assert [{:mobile_idle_days, _}] = errors("soon", "90", "24")
  end

  test "a blank field keeps the saved limit" do
    assert %{mobile_idle_days: 30, mobile_absolute_days: 60} = with_saved(submit("", "60", "").attributes)
  end

  defp errors(idle, absolute, unverified) do
    idle
    |> submit(absolute, unverified)
    |> Map.fetch!(:errors)
    |> Ash.Error.to_error_class()
    |> MobileSessions.form_errors()
  end

  defp submit(idle, absolute, unverified) do
    params =
      MobileSessions.update_params(%{
        "mobile_idle_days" => idle,
        "mobile_absolute_days" => absolute,
        "mobile_unverified_sso_hours" => unverified
      })

    Ash.Changeset.for_update(saved(), :update, params, actor: SystemActor.system(:mobile_limits_test))
  end

  defp with_saved(changes), do: Map.merge(Map.from_struct(saved()), changes)

  defp saved do
    Ecto.put_meta(
      %AuthSettings{
        id: "00000000-0000-4000-8000-000000000003",
        mode: :password_only,
        is_enabled: false,
        mobile_idle_days: 30,
        mobile_absolute_days: 90,
        mobile_unverified_sso_hours: 24
      },
      state: :loaded
    )
  end
end
