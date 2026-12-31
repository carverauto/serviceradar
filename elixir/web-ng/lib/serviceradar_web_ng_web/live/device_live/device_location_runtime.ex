defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntime do
  @moduledoc """
  LiveView event runtime for Device Details geographic location editing.

  Delegates all validation, Ash persistence, RBAC checks, and audit logging to
  the shared `ServiceRadar.Inventory.DeviceLocation` domain service.
  """

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadarWebNG.RBAC

  def assign_defaults(socket) do
    socket
    |> assign(:location_modal_open, false)
    |> assign(:location_form, to_form(default_form_params(), as: :location))
    |> assign(:location_error, nil)
    |> assign(:location_mapbox, %{})
  end

  def open_modal(socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "devices.update") do
      device_row = current_device_row(socket)
      loc = DeviceLocation.extract(device_row)

      params = %{
        "latitude" => format_coord_input(loc.latitude),
        "longitude" => format_coord_input(loc.longitude),
        "site_name" => loc.site_name || "",
        "site_code" => loc.site_code || "",
        "location_pinned" => if(is_nil(loc.location), do: true, else: loc.location_pinned)
      }

      socket
      |> assign(:location_mapbox, load_mapbox_settings(scope))
      |> assign(:location_form, to_form(params, as: :location))
      |> assign(:location_error, nil)
      |> assign(:location_modal_open, true)
    else
      put_flash(socket, :error, "You do not have permission to update device location")
    end
  end

  def close_modal(socket) do
    socket
    |> assign(:location_modal_open, false)
    |> assign(:location_error, nil)
  end

  def handle_map_pick(socket, %{"latitude" => lat, "longitude" => lng}) do
    current = socket.assigns.location_form.params || default_form_params()

    updated =
      current
      |> Map.put("latitude", to_string(lat))
      |> Map.put("longitude", to_string(lng))

    socket
    |> assign(:location_form, to_form(updated, as: :location))
    |> assign(:location_error, nil)
  end

  def handle_form_change(socket, params) when is_map(params) do
    socket
    |> assign(:location_form, to_form(params, as: :location))
    |> assign(:location_error, nil)
  end

  def save(socket, params) when is_map(params) do
    scope = socket.assigns.current_scope
    uid = socket.assigns.device_uid

    attrs = %{
      "latitude" => Map.get(params, "latitude"),
      "longitude" => Map.get(params, "longitude"),
      "site_name" => Map.get(params, "site_name"),
      "site_code" => Map.get(params, "site_code"),
      "location_pinned" => parse_checkbox(Map.get(params, "location_pinned"))
    }

    case service().update(scope, uid, attrs) do
      {:ok, view} ->
        socket
        |> patch_device_row_location(view)
        |> assign(:location_modal_open, false)
        |> assign(:location_error, nil)
        |> put_flash(:info, "Device location saved")

      {:error, :forbidden} ->
        assign(socket, :location_error, "You do not have permission to update device location")

      {:error, :not_found} ->
        assign(socket, :location_error, "Device not found")

      {:error, reason} when is_atom(reason) ->
        assign(socket, :location_error, DeviceLocation.format_validation_error(reason))

      {:error, reason} ->
        assign(socket, :location_error, "Failed to save location: #{inspect(reason)}")
    end
  end

  def clear(socket) do
    scope = socket.assigns.current_scope
    uid = socket.assigns.device_uid

    case service().clear(scope, uid) do
      {:ok, view} ->
        socket
        |> patch_device_row_location(view)
        |> assign(:location_modal_open, false)
        |> assign(:location_error, nil)
        |> put_flash(:info, "Device location cleared")

      {:error, :forbidden} ->
        assign(socket, :location_error, "You do not have permission to clear device location")

      {:error, :not_found} ->
        assign(socket, :location_error, "Device not found")

      {:error, reason} ->
        assign(socket, :location_error, "Failed to clear location: #{inspect(reason)}")
    end
  end

  defp patch_device_row_location(socket, view) do
    updated_results =
      Enum.map(socket.assigns.results || [], fn
        row when is_map(row) -> apply_view_to_row(row, view)
        other -> other
      end)

    updated_device_row =
      case Map.get(socket.assigns, :device_row) do
        row when is_map(row) -> apply_view_to_row(row, view)
        other -> other
      end

    socket
    |> assign(:results, updated_results)
    |> assign(:device_row, updated_device_row)
  end

  defp apply_view_to_row(row, view) do
    metadata =
      row
      |> Map.get("metadata")
      |> case do
        m when is_map(m) -> m
        _ -> %{}
      end
      |> put_or_delete("latitude", view.latitude)
      |> put_or_delete("longitude", view.longitude)
      |> put_or_delete("site_code", view.site_code)
      |> put_or_delete("site_name", view.site_name)
      |> put_or_delete("location_source", view.location_source)
      |> put_or_delete("location_pinned", if(view.location_pinned, do: true))

    row
    |> Map.put("metadata", metadata)
    |> Map.put("location", view.location)
    |> Map.put("latitude", view.latitude)
    |> Map.put("longitude", view.longitude)
    |> Map.put("site_code", view.site_code)
    |> Map.put("site_name", view.site_name)
    |> Map.put("location_source", view.location_source)
    |> Map.put("location_pinned", view.location_pinned)
    |> Map.put("has_location", not is_nil(view.location))
  end

  defp put_or_delete(map, key, nil), do: Map.delete(map, key)
  defp put_or_delete(map, key, value), do: Map.put(map, key, value)

  defp current_device_row(socket) do
    Map.get(socket.assigns, :device_row) ||
      List.first(Enum.filter(socket.assigns.results || [], &is_map/1))
  end

  defp load_mapbox_settings(scope) do
    case MapboxSettings.get_settings(scope: scope, not_found_error?: false) do
      {:ok, %MapboxSettings{} = settings} ->
        %{
          enabled: settings.enabled == true,
          access_token: settings.access_token || "",
          style_light: settings.style_light || "mapbox://styles/mapbox/light-v11",
          style_dark: settings.style_dark || "mapbox://styles/mapbox/dark-v11",
          tile_url_light: settings.tile_url_light || "",
          tile_url_dark: settings.tile_url_dark || "",
          tile_attribution: settings.tile_attribution || ""
        }

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  defp default_form_params do
    %{
      "latitude" => "",
      "longitude" => "",
      "site_name" => "",
      "site_code" => "",
      "location_pinned" => true
    }
  end

  defp format_coord_input(nil), do: ""
  defp format_coord_input(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 6)
  defp format_coord_input(v) when is_integer(v), do: :erlang.float_to_binary(v * 1.0, decimals: 6)
  defp format_coord_input(v), do: to_string(v)

  defp parse_checkbox(true), do: true
  defp parse_checkbox("true"), do: true
  defp parse_checkbox("on"), do: true
  defp parse_checkbox("1"), do: true
  defp parse_checkbox(_), do: false

  defp service do
    Application.get_env(:serviceradar_web_ng, :device_location_service, DeviceLocation)
  end
end
