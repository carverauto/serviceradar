defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceLocationComponents do
  @moduledoc """
  Geographic location summary and interactive Mapbox / fallback location picker
  modal for Device Details.
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Inventory.DeviceLocation

  attr(:device_row, :map, default: nil)
  attr(:can_edit, :boolean, default: false)
  attr(:device_deleted, :boolean, default: false)

  def device_location_summary_block(assigns) do
    location = DeviceLocation.extract(assigns.device_row)
    assigns = assign(assigns, :loc, location)

    ~H"""
    <div
      id="device-location-summary"
      class="mt-2 border-t border-sr-line/60 pt-2 space-y-1 text-sm"
    >
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-medium text-sr-muted flex items-center gap-1">
          <.icon name="hero-map-pin" class="size-3.5 text-sr-brand" /> Geo Location
        </span>
        <div class="flex items-center gap-1.5">
          <.ui_badge :if={@loc.location_pinned} size="xs" variant="info">
            Pinned
          </.ui_badge>
          <.ui_badge :if={is_binary(@loc.location_source)} size="xs" variant="ghost">
            {@loc.location_source}
          </.ui_badge>
          <.ui_button
            :if={@can_edit and not @device_deleted}
            id="device-location-edit-button"
            type="button"
            size="xs"
            variant="ghost"
            phx-click="open_location_modal"
          >
            <.icon name="hero-pencil-square" class="size-3.5" />
            {if @loc.location, do: "Edit", else: "Set"}
          </.ui_button>
        </div>
      </div>

      <div :if={@loc.location} class="space-y-0.5 text-xs">
        <div class="flex items-center gap-2">
          <span class="shrink-0 text-sr-muted">Coordinates:</span>
          <span id="device-location-coords" class="font-mono text-sr-ink">
            {format_coord(@loc.latitude)}, {format_coord(@loc.longitude)}
          </span>
        </div>
        <div
          :if={present?(@loc.site_name) or present?(@loc.site_code)}
          class="flex items-center gap-2"
        >
          <span class="shrink-0 text-sr-muted">Site:</span>
          <span id="device-location-site" class="text-sr-ink">
            {format_site(@loc.site_name, @loc.site_code)}
          </span>
        </div>
      </div>

      <p :if={is_nil(@loc.location)} id="device-location-empty" class="text-xs text-sr-muted">
        Not placed on map
      </p>
    </div>
    """
  end

  attr(:open, :boolean, default: false)
  attr(:form, :any, required: true)
  attr(:error, :string, default: nil)
  attr(:mapbox, :map, default: %{})
  attr(:device_display_name, :string, default: "Device")
  attr(:has_location, :boolean, default: false)

  def device_location_modal(assigns) do
    mapbox = assigns.mapbox || %{}
    enabled? = mapbox_picker_enabled?(mapbox)
    lat_val = form_value(assigns.form, :latitude)
    lng_val = form_value(assigns.form, :longitude)

    assigns =
      assigns
      |> assign(:mapbox_enabled, enabled?)
      |> assign(:mapbox_access_token, Map.get(mapbox, :access_token) || "")
      |> assign(:mapbox_style_light, Map.get(mapbox, :style_light) || "mapbox://styles/mapbox/light-v11")
      |> assign(:mapbox_style_dark, Map.get(mapbox, :style_dark) || "mapbox://styles/mapbox/dark-v11")
      |> assign(:mapbox_tile_light, Map.get(mapbox, :tile_url_light) || "")
      |> assign(:mapbox_tile_dark, Map.get(mapbox, :tile_url_dark) || "")
      |> assign(:mapbox_tile_attribution, Map.get(mapbox, :tile_attribution) || "")
      |> assign(:picker_lat, lat_val)
      |> assign(:picker_lng, lng_val)

    ~H"""
    <div
      :if={@open}
      id="device-location-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/60 p-4"
      role="dialog"
      aria-modal="true"
      aria-labelledby="device-location-modal-title"
    >
      <div class="w-full max-w-2xl rounded-xl border border-sr-line bg-sr-surface shadow-xl">
        <div class="flex items-center justify-between border-b border-sr-line px-5 py-4">
          <div>
            <h3 id="device-location-modal-title" class="text-base font-semibold text-sr-ink">
              Device Geographic Location
            </h3>
            <p class="mt-0.5 text-xs text-sr-muted">
              Click or drag the pin on the map, or enter exact WGS84 coordinates for {@device_display_name}.
            </p>
          </div>
          <.ui_button
            id="device-location-modal-close"
            type="button"
            size="xs"
            variant="ghost"
            phx-click="close_location_modal"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </.ui_button>
        </div>

        <.form
          for={@form}
          id="device-location-form"
          phx-change="location_form_change"
          phx-submit="save_device_location"
          class="p-5 space-y-4"
        >
          <div
            :if={is_binary(@error) and @error != ""}
            id="device-location-error"
            class="rounded-lg border border-error/40 bg-error/10 px-3 py-2 text-xs text-error"
          >
            {@error}
          </div>

          <div
            id="device-location-map-picker"
            phx-hook="MapboxLocationPicker"
            phx-update="ignore"
            class="h-64 w-full overflow-hidden rounded-lg border border-sr-line bg-sr-subtle/30"
            data-enabled={to_string(@mapbox_enabled)}
            data-access-token={@mapbox_access_token}
            data-style-light={@mapbox_style_light}
            data-style-dark={@mapbox_style_dark}
            data-tile-url-light={@mapbox_tile_light}
            data-tile-url-dark={@mapbox_tile_dark}
            data-tile-attribution={@mapbox_tile_attribution}
            data-pick-event="device_location_map_pick"
            data-lat-input="device-location-latitude"
            data-lng-input="device-location-longitude"
            data-lat={@picker_lat}
            data-lng={@picker_lng}
          >
          </div>

          <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <.input
              id="device-location-latitude"
              field={@form[:latitude]}
              type="number"
              label="Latitude"
              step="0.000001"
              min="-90"
              max="90"
              placeholder="37.774900"
            />
            <.input
              id="device-location-longitude"
              field={@form[:longitude]}
              type="number"
              label="Longitude"
              step="0.000001"
              min="-180"
              max="180"
              placeholder="-122.419400"
            />
          </div>

          <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <.input
              id="device-location-site-name"
              field={@form[:site_name]}
              type="text"
              label="Site Name (optional)"
              placeholder="London Telehouse North"
            />
            <.input
              id="device-location-site-code"
              field={@form[:site_code]}
              type="text"
              label="Site Code (optional)"
              placeholder="LON1"
            />
          </div>

          <div class="rounded-lg border border-sr-line/80 bg-sr-subtle/30 px-3 py-2.5">
            <.input
              id="device-location-pinned"
              field={@form[:location_pinned]}
              type="checkbox"
              label="Pin manual coordinates (prevent IPAM / discovery sync from overwriting)"
            />
          </div>

          <div class="flex items-center justify-between gap-2 border-t border-sr-line pt-4">
            <div>
              <.ui_button
                :if={@has_location}
                id="device-location-clear-button"
                type="button"
                size="sm"
                variant="ghost"
                phx-click="clear_device_location"
              >
                Clear Coordinates
              </.ui_button>
            </div>
            <div class="flex items-center gap-2">
              <.ui_button
                type="button"
                size="sm"
                variant="ghost"
                phx-click="close_location_modal"
              >
                Cancel
              </.ui_button>
              <.ui_button
                id="device-location-save-button"
                type="submit"
                size="sm"
                variant="primary"
              >
                Save Location
              </.ui_button>
            </div>
          </div>
        </.form>
      </div>
    </div>
    """
  end

  defp mapbox_picker_enabled?(%{enabled: true, access_token: token}) when is_binary(token) and byte_size(token) > 0,
    do: true

  defp mapbox_picker_enabled?(_), do: false

  defp form_value(form, field) do
    case Phoenix.HTML.Form.input_value(form, field) do
      nil -> ""
      val when is_binary(val) -> String.trim(val)
      val when is_float(val) -> :erlang.float_to_binary(val, decimals: 6)
      val when is_integer(val) -> Integer.to_string(val)
      val -> to_string(val)
    end
  end

  defp format_coord(val) when is_float(val), do: :erlang.float_to_binary(val, decimals: 6)
  defp format_coord(val) when is_integer(val), do: :erlang.float_to_binary(val * 1.0, decimals: 6)
  defp format_coord(val), do: to_string(val)

  defp format_site(name, code) do
    cond do
      present?(name) and present?(code) -> "#{name} (#{code})"
      present?(name) -> name
      present?(code) -> code
      true -> ""
    end
  end

  defp present?(val) when is_binary(val), do: String.trim(val) != ""
  defp present?(_), do: false
end
