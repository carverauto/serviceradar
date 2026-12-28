defmodule ServiceRadar.EventWriter.AxisEventRuleTest do
  @moduledoc """
  One rule says what an AXIS event means, however it arrived. Every event here
  is invented.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.AxisEventRule

  @states_path Path.expand(
                 "../../../../../go/cmd/wasm-plugins/axis/testdata/axis_event_states.json",
                 __DIR__
               )

  @fault "tns1:Device/tnsaxis:HardwareFailure/RadarFailure"
  @motion "tns1:VideoSource/MotionAlarm"

  test "reads active and cleared as the plugin does" do
    cases = @states_path |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")
    assert cases != []

    for %{"data" => data, "state" => expected} <- cases do
      state = AxisEventRule.state(data)
      assert (state && Atom.to_string(state)) == expected, inspect(data)
    end
  end

  test "an event read over WebSocket is stored with its severity and state" do
    for {topic, data, severity, suffix} <- [
          {@fault, %{"disruption" => "1"}, {4, "High", "high"}, " (active)"},
          {@fault, %{"disruption" => "0"}, {1, "Informational", "informational"}, " (cleared)"},
          {@motion, %{"active" => "1"}, {2, "Low", "low"}, " (active)"},
          {@motion, %{"active" => false}, {1, "Informational", "informational"}, " (cleared)"},
          {"tns1:Device/Status", %{"degrees" => "41"}, {1, "Informational", "informational"}, ""}
        ] do
      row = store(topic, data)

      assert {row.severity_id, row.severity, row.log_level} == severity, inspect({topic, data})
      assert row.message == "AXIS event: " <> topic <> suffix
    end
  end

  test "another producer's event keeps its own severity and message" do
    row = store(@fault, %{"disruption" => "1"}, "invented-provider")

    assert {row.severity_id, row.message} == {1, "AXIS event: " <> @fault}
  end

  defp store(topic, data, provider \\ "axis-camera") do
    classified =
      AxisEventRule.put_classification(%{
        "id" => "axis-ws-invented",
        "time" => "2026-01-01T00:00:00Z",
        "class_uid" => 1008,
        "category_uid" => 1,
        "type_uid" => 100_801,
        "activity_id" => 1,
        "severity_id" => 1,
        "severity" => "Informational",
        "log_level" => "informational",
        "message" => "AXIS event: " <> topic,
        "log_provider" => provider,
        "log_name" => "vapix_events",
        "unmapped" => %{
          "axis_ws_payload" => %{
            "params" => %{
              "notification" => %{"topic" => topic, "message" => %{"data" => data}}
            }
          }
        }
      })

    %{
      severity_id: classified["severity_id"],
      severity: classified["severity"],
      log_level: classified["log_level"],
      message: classified["message"]
    }
  end
end
