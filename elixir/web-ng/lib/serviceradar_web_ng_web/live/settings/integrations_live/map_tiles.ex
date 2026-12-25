defmodule ServiceRadarWebNGWeb.Settings.IntegrationsLive.MapTiles do
  @moduledoc """
  The raster tile source for mobile maps and web dashboard fallback maps, on the
  Mapbox tab of `Settings -> Integrations`.

  It has its own form because it does not depend on the Mapbox fields, although
  `MapboxSettings` stores both.
  """

  use ServiceRadarWebNGWeb, :live_component

  alias AshPhoenix.Form
  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNG.Dashboards.MapTileOriginCache
  alias ServiceRadarWebNG.RBAC

  @fields ~w(tile_url_light tile_url_dark tile_attribution)

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(id: assigns.id, scope: assigns.scope)
     # Later updates come from the page around it and must not replace typed text.
     |> assign_new(:form, fn -> form(assigns.settings, assigns.scope.user) end)}
  end

  @impl true
  def handle_event("save_map_tiles", %{"map_tiles" => params}, socket) do
    case RBAC.authorize_current(socket.assigns.scope, ["settings.integrations.manage"]) do
      {:ok, %{user: user}} -> {:noreply, save_current(socket, params, user)}
      {:error, _reason} -> {:noreply, flash(socket, :error, "Not authorized to manage integrations")}
    end
  end

  # The saved record may have changed since the page was opened, and the
  # validation needs the fields as they are now.
  defp save_current(socket, params, user) do
    with {:ok, %MapboxSettings{} = settings} <- MapboxSettings.get_settings(actor: user),
         {:ok, saved} <- save(settings, params, user) do
      MapTileOriginCache.put(saved)
      socket |> assign(:form, form(saved, user)) |> flash(:info, "Map tiles saved")
    else
      {:error, %Phoenix.HTML.Form{errors: [_ | _]} = form} -> assign(socket, :form, form)
      _error -> flash(socket, :error, "Map tiles could not be saved")
    end
  end

  @doc "The form of the saved source."
  @spec form(MapboxSettings.t(), term()) :: Phoenix.HTML.Form.t()
  def form(settings, actor) do
    settings |> Form.for_update(:update, as: "map_tiles", id: "map-tiles", actor: actor) |> to_form()
  end

  @doc "Saves the three fields, or returns the form with its errors and what was typed."
  @spec save(MapboxSettings.t(), map(), term()) :: {:ok, MapboxSettings.t()} | {:error, Phoenix.HTML.Form.t()}
  def save(settings, params, actor) do
    settings |> form(actor) |> Form.submit(params: Map.take(params, @fields))
  end

  defp flash(socket, level, message) do
    send(self(), {:map_tiles_flash, level, message})
    socket
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.panel form={@form} target={@myself} />
    </div>
    """
  end

  attr :form, :any, required: true
  attr :target, :any, default: nil

  def panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">Map tiles for the mobile apps</div>
          <p class="text-xs text-sr-muted">
            The background of maps on phones. Without a source, the apps draw country outlines.
          </p>
        </div>
      </:header>

      <.form for={@form} id="map-tiles-form" phx-submit="save_map_tiles" phx-target={@target}>
        <p id="map-tiles-key-help" class="mb-4 text-xs text-sr-muted">
          Phones load the tiles straight from this address. If it contains a key, everyone who
          can sign in on a phone can see that key, so use one that is limited to this purpose.
        </p>

        <div class="grid grid-cols-1 gap-x-4 lg:grid-cols-2">
          <.input
            field={@form[:tile_url_light]}
            label="Light address"
            placeholder="https://tiles.example.com/light/{z}/{x}/{y}.png"
            autocomplete="off"
            spellcheck="false"
            aria-describedby="map-tiles-url-help map-tiles-key-help"
          />
          <.input
            field={@form[:tile_url_dark]}
            label="Dark address (optional)"
            placeholder="https://tiles.example.com/dark/{z}/{x}/{y}.png"
            autocomplete="off"
            spellcheck="false"
            aria-describedby="map-tiles-url-help map-tiles-key-help"
          />
        </div>
        <p id="map-tiles-url-help" class="mb-4 text-xs text-sr-muted">
          An https address with {"{z}, {x} and {y}"}. Without a dark address, the apps use the
          light one in dark mode too.
        </p>

        <.input
          field={@form[:tile_attribution]}
          label="Attribution"
          autocomplete="off"
          aria-describedby="map-tiles-attribution-help"
        />
        <p id="map-tiles-attribution-help" class="text-xs text-sr-muted">
          Shown on every map. The tile provider's terms decide this text.
        </p>

        <div class="flex items-center justify-end gap-2">
          <.ui_button type="submit" size="sm" variant="primary">Save</.ui_button>
        </div>
      </.form>
    </.ui_panel>
    """
  end
end
