defmodule ServiceRadarWebNGWeb.MobileContract do
  @moduledoc """
  The example responses in `//contracts/mobile`: production view code over invented inputs.
  """

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.MobileJSON
  alias ServiceRadarWebNGWeb.MobileAlertContract
  alias ServiceRadarWebNGWeb.MobileCameraContract
  alias ServiceRadarWebNGWeb.MobileDashboardContract
  alias ServiceRadarWebNGWeb.MobileFeatures
  alias ServiceRadarWebNGWeb.MobilePackageContract
  alias ServiceRadarWebNGWeb.MobileQueryContract

  @permissions ~w(
    analytics.view
    devices.cameras.recordings.view
    devices.view
    observability.logs.view
    observability.netflow.view
  )

  @doc "The response in `contracts/mobile/<name>`."
  def document("discovery.json"), do: MobileJSON.discovery(nil)
  def document("discovery_unavailable.json"), do: MobileJSON.discovery("passive_proxy")

  def document("bootstrap.json") do
    bootstrap(
      {:authored,
       %AuthoredDashboard{
         id: "00000000-0000-4000-8000-000000000002",
         title: "SITE01 overview",
         slug: "site01-overview"
       }}
    )
  end

  # The user's homepage is a page such as the overview, not a dashboard.
  def document("bootstrap_no_home_dashboard.json"), do: bootstrap(nil)

  def document(name) when name in ["dashboard_package.json", "panel_map.json"], do: MobilePackageContract.document(name)

  def document("alert_" <> _action = name), do: MobileAlertContract.document(name)
  def document("camera_" <> _answer = name), do: MobileCameraContract.document(name)
  def document("query_" <> query), do: query |> Path.rootname() |> MobileQueryContract.document()

  def document(name), do: MobileDashboardContract.document(name)

  @doc "The bytes of a `contracts/mobile/<name>` that is not JSON."
  def file("camera_" <> _answer = name), do: MobileCameraContract.file(name)
  def file(name), do: MobilePackageContract.file(name)

  defp bootstrap(home_dashboard) do
    user = %User{
      id: "00000000-0000-4000-8000-000000000001",
      email: Ash.CiString.new("operator@example.com"),
      display_name: "Example Operator",
      role: :operator,
      timezone: "America/Chicago"
    }

    scope = Scope.for_user(user, permissions: MapSet.new(@permissions))
    access = %{package_dashboard?: fn -> false end, view_cameras?: false, view_recordings?: true}

    MobileJSON.bootstrap(%{
      user: user,
      permissions: @permissions,
      features: MobileFeatures.list(scope, access),
      home_dashboard: home_dashboard
    })
  end
end
