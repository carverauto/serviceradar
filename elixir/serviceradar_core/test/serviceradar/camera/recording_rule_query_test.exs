defmodule ServiceRadar.Camera.RecordingRuleQueryTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.RecordingRuleQuery

  test "a rule may filter on what a camera is and where it belongs" do
    for query <- [
          "in:cameras",
          "in:cameras id:00000000-0000-4000-8000-000000000001",
          "in:cameras device_uid:(dev-a,dev-b) name:%Lobby%",
          "in:cameras vendor:axis vendor_camera_id:cam-1",
          "in:cameras agent_id:agent-1 gateway_id:gateway-1",
          "in:cameras !sensor_kind:radar",
          "in:cameras model:%dome% region:west group:doors",
          "in:cameras tags.Zone:private !tags.floor:2"
        ] do
      assert RecordingRuleQuery.validate(query) == {:ok, query}
    end

    assert RecordingRuleQuery.validate("vendor:axis") == {:ok, "in:cameras vendor:axis"}
  end

  test "everything else is refused with a message that names it" do
    for {token, named, reason} <- [
          {"time:last_24h", "time", "as time passes"},
          {"availability:available", "availability", "goes offline"},
          {"lifecycle_state:active", "lifecycle_state", "goes offline"},
          {"include_retired:true", "include_retired", "goes offline"},
          {"last_event_type:motion", "last_event_type", "goes offline"},
          {"viewable:true", "viewable", "goes offline"},
          {"recording_state:waiting", "recording_state", "its own result"},
          {"retention_rule:doors", "retention_rule", "its own result"},
          {"firmware:9", "firmware", "Filter on"},
          {"sort:name:asc", "sort", "every matching camera"},
          {"limit:5", "limit:5", "cannot be used"}
        ] do
      assert {:error, message} = RecordingRuleQuery.validate("in:cameras vendor:axis #{token}")
      assert String.starts_with?(message, named), message
      assert message =~ reason
    end

    assert {:error, message} = RecordingRuleQuery.validate("in:devices vendor:axis")
    assert message =~ "must target cameras"

    assert {:error, message} = RecordingRuleQuery.validate("in:cameras vendor:axis in:devices")
    assert message =~ "must target cameras (in:cameras), not devices"
  end
end
