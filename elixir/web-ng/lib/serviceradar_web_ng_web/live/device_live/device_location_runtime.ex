defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntime do
  @moduledoc """
  LiveView event runtime for Device Details geographic location editing.

  Delegates all validation, Ash persistence, RBAC checks, and audit logging to
  the shared `ServiceRadar.Inventory.DeviceLocation` domain service and
  address autocomplete to `ServiceRadarWebNG.Geo.Geocoder`.
  """

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [cancel_async: 2, connected?: 1, push_event: 3, put_flash: 3, start_async: 3]

  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadarWebNG.Geo.Geocoder
  alias ServiceRadarWebNG.RBAC

  def assign_defaults(socket) do
    socket
    |> assign(:location_modal_open, false)
    |> assign(:location_target_uid, nil)
    |> assign(:location_form, to_form(default_form_params(), as: :location))
    |> assign(:location_error, nil)
    |> assign(:location_mapbox, %{})
    |> assign(:location_address_query, "")
    |> assign(:location_address_suggestions, [])
    |> assign(:location_address_searching, false)
    |> assign(:location_address_searched, false)
    |> assign(:location_address_error, nil)
    |> assign(:location_address_request_ref, nil)
  end

  def open_modal(socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "devices.update") do
      case resolve_verified_device(socket) do
        {:ok, uid, device_row} ->
          loc = DeviceLocation.extract(device_row)

          params = %{
            "latitude" => format_coord_input(loc.latitude),
            "longitude" => format_coord_input(loc.longitude),
            "site_name" => loc.site_name || "",
            "site_code" => loc.site_code || "",
            "location_pinned" => if(is_nil(loc.location), do: true, else: loc.location_pinned)
          }

          socket
          |> cancel_address_search()
          |> assign(:location_target_uid, uid)
          |> assign(:location_mapbox, load_mapbox_settings(scope))
          |> assign(:location_form, to_form(params, as: :location))
          |> assign(:location_error, nil)
          |> assign(:location_address_query, "")
          |> assign(:location_address_suggestions, [])
          |> assign(:location_address_searching, false)
          |> assign(:location_address_searched, false)
          |> assign(:location_address_error, nil)
          |> assign(:location_modal_open, true)

        {:error, message} ->
          put_flash(socket, :error, message)
      end
    else
      put_flash(socket, :error, "You do not have permission to update device location")
    end
  end

  def close_modal(socket) do
    socket
    |> cancel_address_search()
    |> assign(:location_modal_open, false)
    |> assign(:location_target_uid, nil)
    |> assign(:location_error, nil)
    |> assign(:location_address_query, "")
    |> assign(:location_address_suggestions, [])
    |> assign(:location_address_searching, false)
    |> assign(:location_address_searched, false)
    |> assign(:location_address_error, nil)
  end

  def handle_address_search(socket, query) when is_binary(query) do
    socket = cancel_address_search(socket)
    trimmed = String.trim(query)

    if String.length(trimmed) < Geocoder.min_query_length() do
      socket
      |> assign(:location_address_query, query)
      |> assign(:location_address_suggestions, [])
      |> assign(:location_address_searching, false)
      |> assign(:location_address_searched, false)
      |> assign(:location_address_error, nil)
    else
      ref = make_ref()
      scope = socket.assigns.current_scope
      mapbox = Map.get(socket.assigns, :location_mapbox, %{})

      socket =
        socket
        |> assign(:location_address_query, query)
        |> assign(:location_address_searched, false)
        |> assign(:location_address_error, nil)
        |> assign(:location_address_request_ref, ref)

      if connected?(socket) do
        socket
        |> assign(:location_address_searching, true)
        |> start_async({:location_address_search, ref}, fn ->
          geocoder().suggest(trimmed, mapbox: mapbox, scope: scope)
        end)
      else
        assign(socket, :location_address_searching, false)
      end
    end
  end

  def handle_address_search(socket, _query), do: socket

  def finish_address_search(socket, ref, result) do
    if ref == Map.get(socket.assigns, :location_address_request_ref) do
      socket =
        socket
        |> assign(:location_address_request_ref, nil)
        |> assign(:location_address_searching, false)

      case result do
        {:ok, {:ok, suggestions}} when is_list(suggestions) ->
          socket
          |> assign(:location_address_suggestions, suggestions)
          |> assign(:location_address_searched, true)
          |> assign(:location_address_error, nil)

        {:ok, {:error, :rate_limited}} ->
          socket
          |> assign(:location_address_suggestions, [])
          |> assign(:location_address_searched, false)
          |> assign(:location_address_error, "Address lookup rate limit reached. Try again shortly.")

        {:ok, {:error, _reason}} ->
          socket
          |> assign(:location_address_suggestions, [])
          |> assign(:location_address_searched, false)
          |> assign(:location_address_error, "Address search is temporarily unavailable.")

        {:exit, _reason} ->
          socket
          |> assign(:location_address_suggestions, [])
          |> assign(:location_address_searched, false)
          |> assign(:location_address_error, "Address search failed. Try again.")
      end
    else
      socket
    end
  end

  def select_suggestion(socket, raw_index) do
    suggestions = Map.get(socket.assigns, :location_address_suggestions, [])

    with {idx, ""} <- parse_index(raw_index),
         %{} = suggestion <- Enum.at(suggestions, idx) do
      lat_str = format_coord_input(suggestion.latitude)
      lng_str = format_coord_input(suggestion.longitude)
      current = socket.assigns.location_form.params || default_form_params()

      site_name =
        case String.trim(to_string(Map.get(current, "site_name") || "")) do
          "" -> suggestion.site_name || ""
          existing -> existing
        end

      updated =
        current
        |> Map.put("latitude", lat_str)
        |> Map.put("longitude", lng_str)
        |> Map.put("site_name", site_name)

      socket
      |> cancel_address_search()
      |> assign(:location_form, to_form(updated, as: :location))
      |> assign(:location_address_query, suggestion.label)
      |> assign(:location_address_suggestions, [])
      |> assign(:location_address_searching, false)
      |> assign(:location_address_searched, false)
      |> assign(:location_address_error, nil)
      |> assign(:location_error, nil)
      |> push_event("set_location_picker_point", %{
        latitude: suggestion.latitude,
        longitude: suggestion.longitude,
        zoom: 13
      })
    else
      _ -> socket
    end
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

    case verified_mutation_uid(socket) do
      {:ok, uid} ->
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
            |> cancel_address_search()
            |> patch_device_row_location(uid, view)
            |> assign(:location_modal_open, false)
            |> assign(:location_target_uid, nil)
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

      {:error, message} ->
        assign(socket, :location_error, message)
    end
  end

  def clear(socket) do
    scope = socket.assigns.current_scope

    case verified_mutation_uid(socket) do
      {:ok, uid} ->
        case service().clear(scope, uid) do
          {:ok, view} ->
            socket
            |> cancel_address_search()
            |> patch_device_row_location(uid, view)
            |> assign(:location_modal_open, false)
            |> assign(:location_target_uid, nil)
            |> assign(:location_error, nil)
            |> put_flash(:info, "Device location cleared")

          {:error, :forbidden} ->
            assign(socket, :location_error, "You do not have permission to clear device location")

          {:error, :not_found} ->
            assign(socket, :location_error, "Device not found")

          {:error, reason} ->
            assign(socket, :location_error, "Failed to clear location: #{inspect(reason)}")
        end

      {:error, message} ->
        assign(socket, :location_error, message)
    end
  end

  defp cancel_address_search(socket) do
    case Map.get(socket.assigns, :location_address_request_ref) do
      ref when is_reference(ref) ->
        socket
        |> cancel_async({:location_address_search, ref})
        |> assign(:location_address_request_ref, nil)

      _ ->
        socket
    end
  end

  defp parse_index(idx) when is_integer(idx) and idx >= 0, do: {idx, ""}
  defp parse_index(raw) when is_binary(raw), do: Integer.parse(raw)
  defp parse_index(_), do: :error

  defp patch_device_row_location(socket, target_uid, view) do
    updated_results =
      Enum.map(socket.assigns.results || [], fn
        row when is_map(row) ->
          if row_uid(row) == target_uid, do: apply_view_to_row(row, view), else: row

        other ->
          other
      end)

    updated_device_row =
      case Map.get(socket.assigns, :device_row) do
        row when is_map(row) ->
          if row_uid(row) == target_uid, do: apply_view_to_row(row, view), else: row

        other ->
          other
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

  defp resolve_verified_device(socket) do
    page_uid = normalize_uid(Map.get(socket.assigns, :device_uid))
    row = displayed_device_row(socket)
    displayed_uid = row_uid(row)

    cond do
      is_nil(row) or is_nil(displayed_uid) ->
        {:error, "No device is currently loaded for location editing"}

      not is_nil(page_uid) and displayed_uid != page_uid ->
        {:error, "Displayed device does not match the current device page"}

      true ->
        {:ok, displayed_uid, row}
    end
  end

  defp verified_mutation_uid(socket) do
    bound_uid = normalize_uid(Map.get(socket.assigns, :location_target_uid))

    with {:ok, displayed_uid, _row} <- resolve_verified_device(socket) do
      if is_nil(bound_uid) or bound_uid == displayed_uid do
        {:ok, displayed_uid}
      else
        {:error, "Displayed device changed while the location editor was open"}
      end
    end
  end

  defp displayed_device_row(socket) do
    List.first(Enum.filter(socket.assigns.results || [], &is_map/1)) ||
      Map.get(socket.assigns, :device_row)
  end

  defp row_uid(%{} = row) do
    normalize_uid(Map.get(row, "uid") || Map.get(row, :uid))
  end

  defp row_uid(_other), do: nil

  defp normalize_uid(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_uid(_other), do: nil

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

  defp geocoder do
    Application.get_env(:serviceradar_web_ng, :geocoder_service, Geocoder)
  end
end
