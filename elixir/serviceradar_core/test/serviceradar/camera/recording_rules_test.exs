defmodule ServiceRadar.Camera.RecordingRulesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.CameraRecordingRule
  alias ServiceRadar.Camera.RecordingRules
  alias ServiceRadar.Camera.StreamProfile

  @camera "camera-1"
  @stream %StreamProfile{
    id: "stream-1",
    profile_name: "Main",
    relay_eligible: true,
    metadata: %{}
  }

  describe "match/3" do
    test "the first enabled rule that picks the camera decides" do
      rules = [rule("late", 30), rule("off", 10, enabled: false), rule("first", 20)]
      picked = Map.new(rules, &{&1.id, picks([@camera])})

      assert {:rule, %{id: "first"}} = RecordingRules.match(@camera, rules, picked)

      assert {:rule, %{id: "late"}} =
               RecordingRules.match(@camera, rules, %{picked | "first" => picks(["camera-2"])})

      assert RecordingRules.match("camera-3", rules, picked) == :none
    end

    test "a failed query leaves only the cameras picked above it decided" do
      rules = [rule("first", 1), rule("failed", 2), rule("last", 3)]

      selections = %{
        "first" => picks([@camera]),
        "failed" => :error,
        "last" => picks(["camera-2"])
      }

      assert {:rule, %{id: "first"}} = RecordingRules.match(@camera, rules, selections)
      assert {:undecided, %{id: "failed"}} = RecordingRules.match("camera-2", rules, selections)
      assert {:undecided, %{id: "failed"}} = RecordingRules.match("camera-3", rules, selections)
    end

    test "an enabled rule whose query was not run is not read as picking nothing" do
      assert {:undecided, %{id: "new"}} = RecordingRules.match(@camera, [rule("new", 1)], %{})
    end
  end

  describe "decide/2" do
    test "own settings win over any rule, also when a query failed" do
      for match <- [
            {:rule, rule("record", 1)},
            {:rule, do_not_record()},
            {:undecided, rule("failed", 1)},
            :none
          ] do
        assert decide(match, own_settings?: true) == :own_settings
      end
    end

    test "without own settings the matching rule decides" do
      record = rule("record", 1)

      assert decide({:rule, record}) == {:record, record, @stream}
      assert decide({:rule, do_not_record()}) == {:do_not_record, do_not_record()}
      assert decide({:undecided, record}) == {:undecided, record}
      assert decide(:none) == :no_rule
    end

    test "a camera without the named stream waits with the reason" do
      named = rule("named", 1, stream: :named, stream_name: "Sub")

      assert decide({:rule, named}) == {:waiting, named, :no_matching_stream}
    end
  end

  describe "retention/3" do
    test "a recorded stream takes the retention of the rule that picks its camera" do
      stored = {90, "earlier"}
      days = rule("days", 1, retention_mode: :limited, retention_days: 7)
      unlimited = rule("forever", 1, retention_mode: :unlimited)

      assert RecordingRules.retention({:rule, days}, true, stored) == {7, "days"}
      assert RecordingRules.retention({:rule, unlimited}, true, stored) == {:unlimited, "forever"}

      for match <- [{:rule, rule("default", 1)}, {:rule, do_not_record()}, :none] do
        assert RecordingRules.retention(match, true, stored) == nil
      end
    end

    test "a stream that is not recorded, and an undecided camera, keep the retention they had" do
      stored = {90, "earlier"}
      shorter = rule("shorter", 1, retention_mode: :limited, retention_days: 1)

      for match <- [{:rule, shorter}, {:rule, do_not_record()}, {:undecided, shorter}, :none] do
        assert RecordingRules.retention(match, false, stored) == stored
      end

      assert RecordingRules.retention({:undecided, shorter}, true, stored) == stored
    end
  end

  defp decide(match, opts \\ []) do
    RecordingRules.decide(match, Keyword.merge([own_settings?: false, streams: [@stream]], opts))
  end

  defp picks(camera_ids), do: {:ok, MapSet.new(camera_ids)}

  defp do_not_record do
    %CameraRecordingRule{id: "private", enabled: true, priority: 1, action: :do_not_record}
  end

  defp rule(id, priority, attrs \\ []) do
    struct!(
      %CameraRecordingRule{
        id: id,
        enabled: true,
        priority: priority,
        action: :record,
        stream: :highest,
        storage: :installation,
        visual_index: false,
        retention_mode: :installation
      },
      attrs
    )
  end
end
