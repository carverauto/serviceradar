defmodule ServiceRadar.NATS.JetStreamPublishDenialTest do
  @moduledoc """
  A publish the broker denies fails as a denial, on a real nats-server whose user may not
  publish one subject tree.

  The broker never answers a denied publish; it sends the connection an asynchronous
  Permissions Violation. Without classification the publish waits out its PubAck timeout and
  a retrying caller repeats that for every message. A slow broker is not a denial: a publish
  nothing answers, with no violation, stays a timeout. A publish no stream captures fails at
  once, so a producer cannot spend its whole run waiting for acknowledgements.
  """
  use ExUnit.Case, async: false

  alias ServiceRadar.NATS.BrokerErrorLogFilter
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.NATS.PublishDenials
  alias ServiceRadar.NATS.PublishDeniedError
  alias ServiceRadar.NATS.Supervisor, as: NATSSupervisor
  alias ServiceRadar.TestSupport.ExposureBroker

  @moduletag :db_free
  @moduletag :tmp_dir
  @moduletag :capture_log
  @moduletag timeout: 120_000

  @user "synthetic-core"
  @password "synthetic-password"
  @config """
  authorization {
    users = [
      {
        user: "#{@user}"
        password: "#{@password}"
        permissions: {
          publish: { allow: [">"], deny: ["metrics.denied.>"] }
          subscribe: { allow: [">"] }
        }
      }
    ]
  }
  """

  setup do
    :ok = PublishDenials.init()

    :ok =
      BrokerErrorLogFilter.install(
        endpoint: "127.0.0.1",
        credentials: "none"
      )

    on_exit(fn -> :logger.remove_primary_filter(:serviceradar_nats_broker_errors) end)
  end

  test "a denied, a silent and an uncaptured publish each fail with their own reason",
       ctx do
    ExposureBroker.with_broker(
      ctx.tmp_dir,
      fn conn, _port ->
        %{"config" => _} =
          ExposureBroker.request(conn, "$JS.API.STREAM.CREATE.metrics", %{
            name: "metrics",
            subjects: ["metrics.>"],
            storage: "memory"
          })

        assert :ok = JetStreamPublish.publish("metrics.allowed.cpu", "{}")

        assert {:error, %PublishDeniedError{subject: "metrics.denied.cpu"}} =
                 JetStreamPublish.publish("metrics.denied.cpu", "{}", timeout: 1_000)

        # Held: refused without another round trip to the broker.
        {elapsed_us, held} =
          :timer.tc(fn ->
            JetStreamPublish.publish("metrics.denied.cpu", "{}", timeout: 1_000)
          end)

        assert {:error, %PublishDeniedError{subject: "metrics.denied.cpu"}} = held
        assert elapsed_us < 500_000

        # The hold is per subject: an allowed subject still publishes.
        assert :ok = JetStreamPublish.publish("metrics.allowed.memory", "{}")

        # Received, but never answered, and no violation arrives.
        {:ok, _sid} = Gnat.sub(conn, self(), "silent.subject")
        assert {:error, :timeout} = JetStreamPublish.publish("silent.subject", "{}", timeout: 300)

        # Permitted, but no stream captures it.
        assert {elapsed_us, {:error, :no_responders}} =
                 :timer.tc(fn ->
                   JetStreamPublish.publish("unclaimed.subject", "{}", timeout: 30_000)
                 end)

        assert elapsed_us < 5_000_000
      end,
      config: @config,
      connection:
        NATSSupervisor.shared_settings(%{
          username: @user,
          password: @password,
          auth_required: true
        })
    )
  end
end
