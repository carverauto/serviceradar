defmodule ServiceRadarWebNGWeb.CameraStillComponentsTest do
  @moduledoc """
  A camera's still outlives its relay sessions: LiveView keeps the element, and
  the image in it, only while its id stays the same.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.CameraStillComponents

  @moduletag :db_free

  @camera_id "00000000-0000-4000-8000-000000000901"

  test "a camera keeps one still, outside the player, from opening through each session to a failure" do
    opening = stage(%{camera_source_id: @camera_id, session: nil, error: "Opening camera relay"})
    first = stage(%{camera_source_id: @camera_id, session: %{id: "session-1", status: :opening}, error: nil})
    second = stage(%{camera_source_id: @camera_id, session: %{id: "session-2", status: :active}, error: nil})
    failed = stage(%{camera_source_id: @camera_id, session: nil, error: "Assigned agent is offline"})

    still_ids = for page <- [opening, first, second, failed], do: attribute(page, "[phx-hook=CameraStill]", "id")
    assert [[_id]] = Enum.uniq(still_ids)

    assert attribute(opening, "[phx-hook=CameraStill]", "data-src") == ["/api/cameras/#{@camera_id}/snapshot"]
    assert attribute(first, "[phx-hook=CameraRelayStatusStream]", "data-relay-session-id") == ["session-1"]
    assert attribute(first, "[phx-hook=CameraRelayStatusStream] [phx-hook=CameraStill]", "id") == []

    assert LazyHTML.text(opening) =~ "Opening camera relay"
    assert LazyHTML.text(failed) =~ "Assigned agent is offline"
  end

  test "a viewport with no camera asks for no still" do
    page = stage(%{session: nil, error: "No relay-capable camera selected"})

    assert attribute(page, "[phx-hook]", "id") == []
    assert LazyHTML.text(page) =~ "No relay-capable camera selected"
  end

  defp stage(tile) do
    (&CameraStillComponents.camera_stage/1)
    |> render_component(id_prefix: "camera-test", tile: tile, timezone: "Etc/UTC")
    |> LazyHTML.from_fragment()
  end

  defp attribute(page, selector, name), do: page |> LazyHTML.query(selector) |> LazyHTML.attribute(name)
end
