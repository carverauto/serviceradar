defmodule ServiceRadarWebNGWeb.CameraStillComponents do
  @moduledoc """
  A camera's viewport: its latest still at once, and live video over it once
  that plays.

  The still has its own element per camera, outside the player whose id changes
  with every relay session. The snapshot endpoint answers `no-store`, so a still
  inside the player would be fetched again, and flicker, on each new session.
  The `CameraStill` hook owns the element's contents: it fetches the image, says
  when it was taken, and hides that once video plays.
  """
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.CameraRelayComponents

  attr(:id_prefix, :string, required: true)
  attr(:tile, :map, required: true, doc: "`:session`, `:error` and, when a camera is assigned, `:camera_source_id`")
  attr(:timezone, :string, required: true)
  attr(:fullscreen, :boolean, default: false)

  attr(:fallback_error, :string,
    default: "No live relay available",
    doc: "caption when the tile has no error and `show_fallback` is true"
  )

  attr(:show_fallback, :boolean, default: true)

  def camera_stage(assigns) do
    assigns =
      assigns
      |> assign(:camera_source_id, camera_source_id(assigns.tile))
      |> assign(:caption, stage_caption(assigns.tile, assigns.fallback_error, assigns.show_fallback))

    ~H"""
    <div
      id={@camera_source_id && "#{@id_prefix}-stage-#{@camera_source_id}"}
      class="sr-camera-stage"
    >
      <figure
        :if={@camera_source_id}
        id={"#{@id_prefix}-still-#{@camera_source_id}"}
        phx-hook="CameraStill"
        phx-update="ignore"
        data-src={~p"/api/cameras/#{@camera_source_id}/snapshot"}
        data-timezone={@timezone}
        data-relay-session={@tile.session && @tile.session.id}
        class="sr-camera-still"
      >
        <img alt="" />
        <figcaption hidden>Still from <time></time></figcaption>
      </figure>
      <CameraRelayComponents.relay_player
        :if={@tile.session}
        session={@tile.session}
        id_prefix={"#{@id_prefix}-relay"}
        fullscreen={@fullscreen}
      />
      <div :if={!@tile.session && @caption} class="sr-camera-cell-empty">
        <.icon name="hero-video-camera-slash" class="size-8" />
        <span>{@caption}</span>
      </div>
    </div>
    """
  end

  defp stage_caption(tile, fallback, show_fallback) do
    error = Map.get(tile, :error)

    cond do
      is_binary(error) and error != "" -> error
      (show_fallback && is_binary(fallback)) and fallback != "" -> fallback
      true -> nil
    end
  end

  defp camera_source_id(tile) do
    case Map.get(tile, :camera_source_id) do
      id when is_binary(id) -> id
      _none -> nil
    end
  end
end
