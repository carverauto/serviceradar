defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.VisibilityControls do
  @moduledoc """
  Visibility changes on the authored dashboard page.
  """

  use ServiceRadarWebNGWeb, :verified_routes

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3, push_navigate: 2]

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.AccessControls

  @options [{"Private", "private"}, {"Shared", "shared"}, {"Public", "public"}]

  def options, do: @options

  @doc "Records the visibility selected in the form, so its effect can be explained before saving."
  def select(socket, params), do: assign(socket, :selected_visibility, parse(params["visibility"]))

  def save(socket, params) do
    dashboard = socket.assigns.dashboard

    with :ok <- AccessControls.authorize_share(socket),
         visibility when not is_nil(visibility) <- parse(params["visibility"]),
         {:ok, _updated} <-
           Dashboards.update_authored_dashboard(socket.assigns.current_scope, dashboard, %{visibility: visibility}) do
      socket |> put_flash(:info, "Visibility updated") |> refresh()
    else
      nil -> put_flash(socket, :error, "Choose Private, Shared or Public")
      {:error, _reason} -> put_flash(socket, :error, "Visibility could not be updated")
    end
  end

  @doc "Reports an added grant, and that it shared the dashboard when it did."
  def granted(socket, message) do
    before = socket.assigns.dashboard.visibility
    socket = refresh(socket)

    if before == :private and socket.assigns.dashboard.visibility == :shared,
      do: put_flash(socket, :info, message <> ". This dashboard is now Shared."),
      else: put_flash(socket, :info, message)
  end

  # Someone who could change the dashboard only through a grant has no access to
  # it once it is private.
  defp refresh(socket) do
    dashboard = socket.assigns.dashboard
    socket = assign(socket, :selected_visibility, nil)

    case Dashboards.get_authored_dashboard(socket.assigns.current_scope, dashboard.id, load: []) do
      {:ok, %{visibility: visibility}} -> assign(socket, :dashboard, %{dashboard | visibility: visibility})
      {:error, :not_found} -> push_navigate(socket, to: ~p"/dashboards")
      {:error, _reason} -> socket
    end
  end

  defp parse("private"), do: :private
  defp parse("shared"), do: :shared
  defp parse("public"), do: :public
  defp parse(_visibility), do: nil
end
