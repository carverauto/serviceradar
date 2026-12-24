defmodule ServiceRadarWebNGWeb.CameraSensorComponents do
  @moduledoc """
  The "Radar" label a radar carries wherever a camera source is named. A source
  whose plugin reported no kind is a camera and carries no label.
  """
  use ServiceRadarWebNGWeb, :html

  @doc "A compact \"Radar\" badge for a camera source or live tile that is a radar."
  attr :source, :map, required: true

  def radar_badge(assigns) do
    ~H"""
    <.ui_badge
      :if={Map.get(@source, :sensor_kind) == :radar}
      variant="info"
      size="xs"
      class="shrink-0"
      data-role="camera-radar-badge"
      title="This source is a radar"
    >
      Radar
    </.ui_badge>
    """
  end
end
