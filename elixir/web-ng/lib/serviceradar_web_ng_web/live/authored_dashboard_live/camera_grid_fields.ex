defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraGridFields do
  @moduledoc "The panel editor's camera grid options."
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Dashboards.CameraGrid
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraPinPicker

  attr :form, :any, required: true
  attr :panel_id, :string, required: true
  attr :scope, :any, required: true

  def camera_grid_fields(assigns) do
    ~H"""
    <section
      id="camera-grid-fields"
      class="grid grid-cols-1 gap-3 rounded-lg border border-sr-line bg-sr-surface p-3 lg:col-span-2 lg:grid-cols-2"
    >
      <div class="lg:col-span-2">
        <h4 class="text-xs font-semibold uppercase tracking-normal text-sr-muted">Camera grid</h4>
        <p class="mt-1 text-xs text-sr-muted">
          Pinned cameras come first, then the cameras the query selects. Viewers see only the cameras they may view.
        </p>
      </div>
      <.input
        field={@form[:camera_page_size]}
        type="select"
        label="Tiles per page"
        options={Enum.map(CameraGrid.page_sizes(), &{to_string(&1), to_string(&1)})}
      />
      <.input
        field={@form[:camera_show_offline]}
        type="select"
        label="Offline cameras"
        options={[{"Keep their tiles", "true"}, {"Leave them out", "false"}]}
      />
      <.input
        field={@form[:camera_tour_seconds]}
        type="number"
        label="Tour interval seconds (empty for no tour)"
        min={CameraGrid.tour_seconds().first}
        max={CameraGrid.tour_seconds().last}
      />
      <div class="lg:col-span-2">
        <.live_component
          module={CameraPinPicker}
          id={"camera-pins-#{@panel_id}"}
          name={@form[:camera_pins].name}
          value={@form[:camera_pins].value}
          scope={@scope}
        />
      </div>
    </section>
    """
  end
end
