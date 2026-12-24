defmodule ServiceRadarWebNGWeb.Api.MobileJSONTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNGWeb.Api.MobileJSON
  alias ServiceRadarWebNGWeb.MobilePackageContract

  @moduletag :db_free

  test "a home package says whether the app can draw it or must open the browser" do
    instance = MobilePackageContract.instance(nil)
    assert %{type: "package", id: "terminal-map", native: true} = home(instance)

    web_only = update_in(instance.dashboard_package.manifest, &Map.delete(&1, "mobile_view"))
    assert %{native: false} = home(web_only)
  end

  defp home(instance) do
    MobileJSON.bootstrap(%{
      user: %User{email: "operator@example.com"},
      permissions: [],
      features: [],
      home_dashboard: {:package, instance}
    }).home_dashboard
  end
end
