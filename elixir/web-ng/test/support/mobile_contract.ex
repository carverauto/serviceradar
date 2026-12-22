defmodule ServiceRadarWebNGWeb.MobileContract do
  @moduledoc """
  The example responses in `//contracts/mobile`: production view code over invented inputs.
  """

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.MobileJSON
  alias ServiceRadarWebNGWeb.MobileFeatures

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
    user = %User{
      id: "00000000-0000-4000-8000-000000000001",
      email: Ash.CiString.new("operator@example.com"),
      display_name: "Example Operator",
      role: :operator,
      timezone: "America/Chicago"
    }

    MobileJSON.bootstrap(%{
      user: user,
      permissions: @permissions,
      features: MobileFeatures.list(Scope.for_user(user, permissions: MapSet.new(@permissions))),
      home_dashboard:
        {:authored,
         %AuthoredDashboard{
           id: "00000000-0000-4000-8000-000000000002",
           title: "SITE01 overview",
           slug: "site01-overview"
         }}
    })
  end
end
