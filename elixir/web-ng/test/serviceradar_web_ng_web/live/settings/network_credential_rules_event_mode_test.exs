defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventModeTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.IntegrationCatalog
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventMode

  @moduletag :db_free

  @axis_path Path.expand("../../../../../../go/cmd/wasm-plugins/axis", __DIR__)

  test "the shipped AXIS plugin offers live events and is sampled until an operator chooses them" do
    axis = shipped_axis_profile()

    assert EventMode.supported?(axis)
    assert EventMode.form_value(%{}, axis) == "pull_websocket"

    assert Enum.map(EventMode.options("pull_websocket"), &elem(&1, 1)) == ["pull_websocket", "listen_websocket"]

    assert EventMode.put_metadata(%{"rtsp_port" => 8554}, axis, %{"event_mode" => "listen_websocket"}) ==
             %{"rtsp_port" => 8554, "event_mode" => "listen_websocket"}
  end

  test "a plugin version that cannot keep connections open does not offer them" do
    older =
      put_in(
        shipped_axis_profile(),
        ["config_schema", "properties", "event_mode", "enum"],
        ["pull_websocket", "mqtt_push", "disabled"]
      )

    for profile <- [older, %{}, nil] do
      refute EventMode.supported?(profile)
      assert EventMode.put_form_default(%{"event_mode" => "listen_websocket"}, profile) == %{}
      assert EventMode.put_metadata(%{"a" => 1}, profile, %{"event_mode" => "listen_websocket"}) == %{"a" => 1}
    end
  end

  test "a rule set up for another mode keeps it" do
    axis = shipped_axis_profile()

    assert EventMode.form_value(%{"event_mode" => " MQTT_Push "}, axis) == "mqtt_push"

    assert Enum.map(EventMode.options("mqtt_push"), &elem(&1, 1)) ==
             ["pull_websocket", "listen_websocket", "mqtt_push"]

    assert EventMode.put_metadata(%{}, axis, %{"event_mode" => "mqtt_push"}) == %{"event_mode" => "mqtt_push"}
  end

  test "an unknown mode is not stored" do
    axis = shipped_axis_profile()
    stored = %{"event_mode" => "listen_websocket"}

    assert EventMode.form_value(%{"event_mode" => "invented"}, axis) == "pull_websocket"
    assert EventMode.put_metadata(stored, axis, %{"event_mode" => "invented"}) == stored
  end

  defp shipped_axis_profile do
    manifest = @axis_path |> Path.join("plugin.yaml") |> File.read!() |> YamlElixir.read_from_string!()

    package = %{
      id: "pkg-axis",
      plugin_id: manifest["id"],
      version: manifest["version"],
      manifest: manifest,
      config_schema: @axis_path |> Path.join("config.schema.json") |> File.read!() |> Jason.decode!()
    }

    {:ok, catalog} = IntegrationCatalog.from_packages([package])
    Enum.find(catalog.credential_profiles, &(&1["provider"] == "axis"))
  end
end
