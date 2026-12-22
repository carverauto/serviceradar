defmodule ServiceRadar.Camera.RecordingEventReplayTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.RecordingEventReplay

  @request %{
    "request_id" => "0b1e3c5a-7d2f-4e6a-9c8b-1a2b3c4d5e6f",
    "event_type" => "block.cataloged",
    "from" => "2026-12-01T00:00:00Z",
    "to" => "2026-12-08T00:00:00Z"
  }

  # Each of these is answered before the catalog or the outbox is read.
  test "refuses a request it cannot bound" do
    for {change, error} <- [
          {%{"request_id" => nil}, "invalid_request_id"},
          {%{"request_id" => "not-a-uuid"}, "invalid_request_id"},
          {%{"request_id" => "0b1e3c5a-7d2f-4e6a-9c8b-1a2b3c4d5e6g"}, "invalid_request_id"},
          {%{"request_id" => "{0b1e3c5a-7d2f-4e6a-9c8b-1a2b3c4d5e6f}"}, "invalid_request_id"},
          {%{"request_id" => String.duplicate("a", 4096)}, "invalid_request_id"},
          {%{"request_id" => 7}, "invalid_request_id"},
          {%{"event_type" => "block.deleted"}, "invalid_event_type"},
          {%{"event_type" => nil}, "invalid_event_type"},
          {%{"to" => "2026-12-01T00:00:00Z"}, "invalid_window"},
          {%{"to" => "2026-11-30T00:00:00Z"}, "invalid_window"},
          {%{"from" => "2026-12-01"}, "invalid_window"},
          {%{"from" => 1_764_547_200}, "invalid_window"},
          {%{"to" => "2027-03-01T00:00:01Z"}, "window_too_large"},
          {%{"to" => "2026-12-08T00:00:00.0000001Z"}, "invalid_window_precision"},
          {%{"from" => "2026-12-01T00:00:00.1234567+00:00"}, "invalid_window_precision"},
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
