defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventCollectionTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventCollection

  @moduletag :db_free

  defp profile(default) do
    %{
      "provisioning" => %{
        "consumers" => [
          %{"params" => %{"host" => %{"$source" => "rule", "field" => "id"}}},
          %{
            "params" => %{
              "collect_events" => %{
                "$source" => "metadata",
                "key" => "collect_events",
                "type" => "boolean",
                "default" => default
              }
            }
          }
        ]
      }
    }
  end

  @unsupported %{"provisioning" => %{"consumers" => [%{"params" => %{}}]}}

  # The plugin runtime reads these spellings of a boolean from rule metadata, so
  # the form must show what the plugin would do rather than reset it on save.
  @cases [
    {true, true},
    {"true", true},
    {"on", true},
    {"1", true},
    {1, true},
    {false, false},
    {"false", false},
    {"off", false},
    {"0", false},
    {0, false}
  ]

  test "shows the value the plugin reads, and the manifest default when there is none" do
    for default <- [true, false] do
      profile = profile(default)

      for {stored, expected} <- @cases do
        assert EventCollection.form_value(%{"collect_events" => stored}, profile) == expected,
               "stored #{inspect(stored)} with default #{default}"

        assert EventCollection.put_metadata(%{"rtsp_port" => 8554}, profile, %{"collect_events" => stored}) ==
                 %{"rtsp_port" => 8554, "collect_events" => expected}
      end

      for metadata <- [%{}, %{"collect_events" => "maybe"}, %{"collect_events" => nil}] do
        assert EventCollection.form_value(metadata, profile) == default
        assert EventCollection.put_metadata(%{}, profile, metadata) == %{"collect_events" => default}
      end

      assert EventCollection.put_form_default(%{}, profile) == %{"collect_events" => default}

      assert EventCollection.put_form_default(%{"collect_events" => "false"}, profile) ==
               %{"collect_events" => "false"}
    end

    refute EventCollection.supported?(@unsupported)
    refute EventCollection.form_value(%{"collect_events" => true}, @unsupported)
    assert EventCollection.put_form_default(%{"collect_events" => "true", "name" => "x"}, @unsupported) == %{"name" => "x"}
    assert EventCollection.put_metadata(%{}, @unsupported, %{"collect_events" => "true"}) == %{}
  end
end
