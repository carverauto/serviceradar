defmodule ServiceRadar.Camera.RecordingEventReplayTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.RecordingEventReplay

  @request %{
    "event_type" => "block.cataloged",
    "from" => "2026-12-01T00:00:00Z",
    "to" => "2026-12-08T00:00:00Z"
  }

  # Each of these is answered before the catalog or the outbox is read.
  test "refuses a request it cannot bound" do
    for {change, error} <- [
          {%{"event_type" => "block.deleted"}, "invalid_event_type"},
          {%{"event_type" => nil}, "invalid_event_type"},
          {%{"to" => "2026-12-01T00:00:00Z"}, "invalid_window"},
          {%{"to" => "2026-11-30T00:00:00Z"}, "invalid_window"},
          {%{"from" => "2026-12-01"}, "invalid_window"},
          {%{"from" => 1_764_547_200}, "invalid_window"},
          {%{"to" => "2027-03-01T00:00:01Z"}, "window_too_large"},
          {%{"limit" => 0}, "invalid_limit"},
          {%{"limit" => 501}, "invalid_limit"},
          {%{"limit" => "10"}, "invalid_limit"},
          {%{"cursor" => "not-a-cursor"}, "invalid_cursor"},
          {%{"cursor" => 7}, "invalid_cursor"}
        ] do
      body = @request |> Map.merge(change) |> Jason.encode!()
      assert RecordingEventReplay.replay(body) == %{"error" => error}, inspect(change)
    end

    for body <- ["not json", "[]"] do
      assert RecordingEventReplay.replay(body) == %{"error" => "invalid_request"}
    end
  end
end
