defmodule ServiceRadar.EventWriter.ReleaseRuntimeConfigTest do
  use ExUnit.Case, async: false

  @moduletag :db_free
  # The release loads serviceradar_core_elx's runtime config, not this app's,
  # and it once carried a stale ATTRIBUTED_FLOW registration nothing consumes.
  @runtime_config Path.expand("../../../../serviceradar_core_elx/config/runtime.exs", __DIR__)
  @external_resource @runtime_config

  test "release config provisions no attributed-flow subject, stream, or durable" do
    event_writer = event_writer_config()

    for entry <- provisioned_entries(event_writer) do
      refute entry[:name] in ["ATTRIBUTED_FLOW", "ATTRIBUTED_FLOW_EVENTS_DRAIN"],
             "release config must not provision #{inspect(entry[:name])}"

      refute entry[:stream_name] == "attributed_flow",
             "release config must not consume stream #{inspect(entry[:stream_name])}"

      subject = entry[:subject] || ""

      refute String.starts_with?(subject, "flow.attributed."),
             "release config must not consume #{inspect(subject)}"
    end
  end

  test "release config declares no events-stream flow drains" do
    event_writer = event_writer_config()

    for entry <- provisioned_entries(event_writer) do
      refute String.ends_with?(entry[:name] || "", "_EVENTS_DRAIN"),
             "release config must not declare #{inspect(entry[:name])}"

      refute entry[:stream_name] == "events" and
               String.starts_with?(entry[:subject] || "", "flows.raw."),
             "release config must not drain #{inspect(entry[:subject])} from events"
    end
  end

  test "release config consumes agent-relayed webhook records without owning ADDON_RECORDS" do
    entry =
      event_writer_config()
      |> provisioned_entries()
      |> Enum.find(&(&1[:subject] == "addons.records.webhook.v1"))

    assert entry, "release config must consume addons.records.webhook.v1"
    assert entry[:stream_name] == "ADDON_RECORDS"
    assert entry[:processor] == ServiceRadar.EventWriter.Processors.WebhookRecords
    assert entry[:ensure_stream] == false
    assert entry[:allow_stream_fallback] == false
  end

  defp provisioned_entries(event_writer) do
    Enum.flat_map([:streams, :flow_streams], fn key ->
      entries = event_writer[key]

      assert is_list(entries) and entries != [],
             "release config must declare EventWriter #{inspect(key)}"

      entries
    end)
  end

  # Same minimal env the file needs to evaluate: a syntactically valid
  # cloak key and a dummy database URL (never connected), with EventWriter
  # enabled as the chart deploys it.
  @base_env %{
    "EVENT_WRITER_ENABLED" => "true",
    "NATS_CREDS_FILE" => "/run/serviceradar/creds/core.creds",
    "CLOAK_KEY" => Base.encode64(:binary.copy(<<7>>, 32)),
    "DATABASE_URL" => "ecto://user:pass@localhost/release_config_test",
    "SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED" => "false"
  }

  test "writer-only release supplies Core coordinator connection and shared durable settings" do
    config =
      event_writer_config(%{
        "EVENT_WRITER_ENABLED" => "false",
        "TELEMETRY_WRITER_ENABLED" => "true",
        "EVENT_WRITER_CONSUMER_NAME" => "example-writer",
        "NATS_URL" => "nats://broker.example.com:4222"
      })

    assert config[:enabled] == false
    assert config[:consumer_name] == "example-writer"
    assert config[:nats][:host] == "broker.example.com"
    assert config[:nats][:creds_file] == @base_env["NATS_CREDS_FILE"]
  end

  defp event_writer_config(overrides \\ %{}) do
    env = Map.merge(@base_env, overrides)
    previous = Map.new(env, fn {key, _value} -> {key, System.get_env(key)} end)

    Enum.each(env, fn {key, value} -> System.put_env(key, value) end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    Config.Reader.read!(@runtime_config, env: :prod)[:serviceradar_core][
      ServiceRadar.EventWriter
    ]
  end
end
