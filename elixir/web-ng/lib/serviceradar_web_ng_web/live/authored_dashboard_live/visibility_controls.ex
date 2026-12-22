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

  @doc """
  Records the visibility selected in the form, so its effect can be explained
  before saving. Choosing Private rereads the visibility and the grants it
  would withdraw.
  """
  def select(socket, params) do
    visibility = parse(params["visibility"])
    socket = assign(socket, :selected_visibility, visibility)

    if visibility == :private, do: reload_for_private(socket), else: socket
  end

  def save(socket, params) do
    with :ok <- AccessControls.authorize_share(socket),
         visibility when not is_nil(visibility) <- parse(params["visibility"]),
         {:ok, current} <- read_current(socket),
         {:ok, %{visibility: ^visibility}} <-
           Dashboards.update_authored_dashboard(socket.assigns.current_scope, current, %{visibility: visibility}) do
      socket |> put_flash(:info, "Visibility updated") |> refresh()
    else
      nil -> put_flash(socket, :error, "Choose Private, Shared or Public")
      {:error, :not_found} -> push_navigate(socket, to: ~p"/dashboards")
      {:error, _reason} -> put_flash(socket, :error, "Visibility could not be updated")
      {:ok, _updated} -> socket |> put_flash(:error, "Visibility could not be updated") |> refresh()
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

  defp reload_for_private(socket) do
    case read_current(socket) do
      {:ok, current} -> socket |> put_current(current) |> reload_grants()
      {:error, _reason} -> assign(socket, :grants_unknown?, true)
    end
  end

  defp reload_grants(socket) do
    grants = Dashboards.list_authored_access_grants(socket.assigns.current_scope, socket.assigns.dashboard.id)
    socket |> assign(:access_grants, grants) |> assign(:grants_unknown?, false)
  rescue
    _error -> assign(socket, :grants_unknown?, true)
  end

  # Someone who could change the dashboard only through a grant has no access to
  # it once it is private.
  defp refresh(socket) do
    socket = socket |> assign(:selected_visibility, nil) |> assign(:grants_unknown?, false)

    case read_current(socket) do
      {:ok, current} -> put_current(socket, current)
      {:error, :not_found} -> push_navigate(socket, to: ~p"/dashboards")
      {:error, _reason} -> socket
    end
  end

  defp read_current(socket) do
    Dashboards.get_authored_dashboard(socket.assigns.current_scope, socket.assigns.dashboard.id, load: [])
  end

  defp put_current(socket, %{visibility: visibility}) do
    assign(socket, :dashboard, %{socket.assigns.dashboard | visibility: visibility})
  end

  defp parse("private"), do: :private
  defp parse("shared"), do: :shared
  defp parse("public"), do: :public
  defp parse(_visibility), do: nil
end
