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

  test "release config leaves addons.records.webhook.v1 to Webhooks.RecordConsumer" do
    entry =
      event_writer_config()
      |> provisioned_entries()
      |> Enum.find(&(&1[:subject] == "addons.records.webhook.v1"))

    refute entry, "EventWriter release config must not consume addons.records.webhook.v1"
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

  test "runtime configs retain their delivery limits and share the default subscription definitions" do
    defaults = ServiceRadar.EventWriter.Config.default_streams()

    assert %{
             consumer_pull_batch_size: 64,
             consumer_max_deliver: 5,
             stream_duplicate_window: 120_000_000_000
           } =
             Enum.find(defaults, &(&1.name == "METRICS"))

    for {path, limit} <- [{"config/runtime.exs", 5}, {@runtime_config, -1}] do
      streams = event_writer_config(%{}, path)[:streams]

      assert [%{consumer_pull_batch_size: 4, consumer_max_deliver: ^limit} = metrics] =
               Enum.filter(streams, &(&1.name == "METRICS"))

      refute Map.has_key?(metrics, :stream_duplicate_window)

      non_metrics = fn list ->
        list |> Enum.reject(&(&1.name == "METRICS")) |> Enum.sort_by(& &1.name)
      end

      assert non_metrics.(streams) == non_metrics.(defaults)
    end
  end

  defp event_writer_config(overrides \\ %{}, path \\ @runtime_config) do
    env = Map.merge(@base_env, overrides)
    previous = Map.new(env, fn {key, _value} -> {key, System.get_env(key)} end)

    Enum.each(env, fn {key, value} -> System.put_env(key, value) end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    Config.Reader.read!(path, env: :prod)[:serviceradar_core][
      ServiceRadar.EventWriter
    ]
  end
end
