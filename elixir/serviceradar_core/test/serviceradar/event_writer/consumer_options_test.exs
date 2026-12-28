defmodule ServiceRadar.EventWriter.ConsumerOptionsTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.NATS.CertificateAuthorizationToken

  describe "load/0" do
    test "worker flow control can be overridden for EVENTS independently of other events stream consumers" do
      vars = %{
        "EVENT_WRITER_EVENTS_PULL_BATCH_SIZE" => "24",
        "EVENT_WRITER_EVENTS_MAX_ACK_PENDING" => "192"
      }

      previous = Map.new(vars, fn {name, _} -> {name, System.get_env(name)} end)

      on_exit(fn ->
        Enum.each(previous, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end)

      original = Config.load().streams
      System.put_env(vars)
      streams = Config.load().streams
      events = Enum.find(streams, &(&1.name == "EVENTS"))

      assert events.consumer_pull_batch_size == 24
      assert events.consumer_max_ack_pending == 192

      assert Enum.reject(streams, &(&1.name == "EVENTS")) ==
               Enum.reject(original, &(&1.name == "EVENTS"))
    end

    test "returns Config struct" do
      config = Config.load()

      assert %Config{} = config
      assert is_boolean(config.enabled)
      assert is_map(config.nats)
      assert is_integer(config.batch_size)
      assert is_integer(config.batch_timeout)
      assert is_binary(config.consumer_name)
      assert is_list(config.streams)
    end

    test "loads default NATS configuration" do
      config = Config.load()

      assert config.nats.host == "localhost"
      assert config.nats.port == 4222
    end

    test "builds stable durable names for stream configs" do
      assert Config.durable_name("serviceradar-event-writer", "OTEL_METRICS") ==
               "serviceradar-event-writer-otel-metrics"

      assert Config.durable_name("serviceradar-event-writer", "ARANCINI_CAUSAL") ==
               "serviceradar-event-writer-arancini-causal"
    end

    # The consumer reconciler deletes every retired durable, so a retired name
    # that matches a durable EventWriter still builds would delete a live
    # consumer, and its pending messages with it, on every restart.
    test "no retired consumer is a durable the shared or flow pipeline builds" do
      config = Config.load()

      live =
        for pipeline <- [config, Config.load_flow()],
            stream <- pipeline.streams,
            into: MapSet.new() do
          key = Map.get(stream, :durable_source_name) || stream.name

          {Config.jetstream_stream_name(stream), Config.durable_name(pipeline.consumer_name, key)}
        end

      for retired <- config.retired_consumers do
        refute MapSet.member?(live, {retired.stream_name, retired.consumer_name}),
               "retired consumer #{retired.stream_name}/#{retired.consumer_name} is a live durable"
      end
    end

    test "retires orphan raw-flow drain, attributed-flow, and legacy BMP durables" do
      config = Config.load()
      retired = MapSet.new(config.retired_consumers, &{&1.stream_name, &1.consumer_name})

      assert MapSet.member?(retired, {"events", "serviceradar-event-writer-sflow-raw"})
      assert MapSet.member?(retired, {"events", "serviceradar-event-writer-netflow-raw"})
      assert MapSet.member?(retired, {"events", "serviceradar-event-writer-bmp-causal"})
      assert MapSet.member?(retired, {"events", "serviceradar-event-writer-attributed-flow"})

      assert MapSet.member?(
               retired,
               {"attributed_flow", "serviceradar-event-writer-attributed-flow"}
             )

      refute MapSet.member?(retired, {"flows", "serviceradar-event-writer-sflow-raw"})
      refute MapSet.member?(retired, {"flows", "serviceradar-event-writer-netflow-raw"})

      previous = System.get_env("EVENT_WRITER_CONSUMER_NAME")
      System.put_env("EVENT_WRITER_CONSUMER_NAME", "custom-consumer")

      on_exit(fn ->
        if previous,
          do: System.put_env("EVENT_WRITER_CONSUMER_NAME", previous),
          else: System.delete_env("EVENT_WRITER_CONSUMER_NAME")
      end)

      custom_retired =
        MapSet.new(Config.load().retired_consumers, &{&1.stream_name, &1.consumer_name})

      assert MapSet.member?(custom_retired, {"events", "custom-consumer-bmp-causal"})
      assert MapSet.member?(custom_retired, {"events", "serviceradar-event-writer-bmp-causal"})
    end

    test "uses default batch settings" do
      config = Config.load()

      assert config.batch_size == 100
      assert config.batch_timeout == 1000
    end

    test "uses default consumer name" do
      config = Config.load()

      assert config.consumer_name == "serviceradar-event-writer"
    end

    test "parses NATS URL from environment" do
      System.put_env("EVENT_WRITER_NATS_URL", "nats://custom-host:5222")
      on_exit(fn -> System.delete_env("EVENT_WRITER_NATS_URL") end)

      config = Config.load()

      assert config.nats.host == "custom-host"
      assert config.nats.port == 5222
    end

    @tag :tmp_dir
    test "a blank credentials override keeps the configured credentials", %{tmp_dir: dir} do
      creds_file = Path.join(dir, "shared.creds")

      user = CertificateAuthorizationToken.new_key(:user)
      jwt = user_jwt(user)
      File.write!(creds_file, creds(jwt, user.seed))

      previous = System.get_env("EVENT_WRITER_NATS_CREDS_FILE")

      on_exit(fn ->
        if previous,
          do: System.put_env("EVENT_WRITER_NATS_CREDS_FILE", previous),
          else: System.delete_env("EVENT_WRITER_NATS_CREDS_FILE")
      end)

      for blank <- ["", "  "] do
        System.put_env("EVENT_WRITER_NATS_CREDS_FILE", blank)
        nats = Config.build_nats_config(creds_file: creds_file)

        assert nats.creds_file == creds_file
        assert nats.jwt == jwt
        assert nats.nkey_seed == user.seed
      end
    end

    @tag :tmp_dir
    test "refuses a configured credentials file without a usable JWT and seed", %{tmp_dir: dir} do
      user = CertificateAuthorizationToken.new_key(:user)
      other = CertificateAuthorizationToken.new_key(:user)
      jwt = user_jwt(user)
      [header, body, _signature] = String.split(jwt, ".")
      [_, _, other_signature] = other |> user_jwt() |> String.split(".")

      previous = System.get_env("EVENT_WRITER_NATS_CREDS_FILE")
      System.delete_env("EVENT_WRITER_NATS_CREDS_FILE")

      on_exit(fn ->
        if previous, do: System.put_env("EVENT_WRITER_NATS_CREDS_FILE", previous)
      end)

      for {name, content} <- [
            {"missing", nil},
            {"empty", ""},
            {"jwt-only", jwt_block(jwt)},
            {"seed-only", seed_block(user.seed)},
            {"text-jwt", creds("synthetic-jwt", user.seed)},
            {"unsigned-jwt", creds(header <> "." <> body <> ".", user.seed)},
            {"forged-jwt", creds(Enum.join([header, body, other_signature], "."), user.seed)},
            {"text-seed", creds(jwt, "synthetic-seed")},
            {"other-seed", creds(jwt, other.seed)}
          ] do
        creds_file = Path.join(dir, "#{name}.creds")
        if content, do: File.write!(creds_file, content)

        assert_raise ArgumentError, ~r/#{name}\.creds is unusable/, fn ->
          Config.build_nats_config(creds_file: creds_file)
        end
      end
    end

    test "parses batch settings from environment" do
      System.put_env("EVENT_WRITER_BATCH_SIZE", "200")
      System.put_env("EVENT_WRITER_BATCH_TIMEOUT", "2000")

      on_exit(fn ->
        System.delete_env("EVENT_WRITER_BATCH_SIZE")
        System.delete_env("EVENT_WRITER_BATCH_TIMEOUT")
      end)

      config = Config.load()

      assert config.batch_size == 200
      assert config.batch_timeout == 2000
    end

    test "parses consumer name from environment" do
      System.put_env("EVENT_WRITER_CONSUMER_NAME", "custom-consumer")
      on_exit(fn -> System.delete_env("EVENT_WRITER_CONSUMER_NAME") end)

      config = Config.load()

      assert config.consumer_name == "custom-consumer"
    end
  end

  describe "flow-control configuration" do
    test "defaults bound in-flight tightly, not at the old 5000" do
      config = Config.load()

      assert config.max_ack_pending == 256
      assert config.consumer_pull_batch_size == 16
      assert config.max_ack_pending < 5_000
      assert config.processor_concurrency == 10
      assert config.ack_wait_ns == 120_000_000_000
      assert config.max_deliver == 5
    end

    test "exposes the documented defaults" do
      assert Config.default_max_ack_pending() == 256
      assert Config.default_consumer_pull_batch_size() == 16
      assert Config.default_processor_concurrency() == 10
      assert Config.default_ack_wait_ns() == 120_000_000_000
      assert Config.default_max_deliver() == 5
    end

    test "max_ack_pending is tunable from the environment without a rebuild" do
      System.put_env("EVENT_WRITER_MAX_ACK_PENDING", "512")
      on_exit(fn -> System.delete_env("EVENT_WRITER_MAX_ACK_PENDING") end)

      assert Config.load().max_ack_pending == 512
    end

    test "pull batch size is tunable from the environment without a rebuild" do
      System.put_env("EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE", "32")
      on_exit(fn -> System.delete_env("EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE") end)

      assert Config.load().consumer_pull_batch_size == 32
    end

    test "processor concurrency is tunable from the environment" do
      System.put_env("EVENT_WRITER_PROCESSOR_CONCURRENCY", "20")
      on_exit(fn -> System.delete_env("EVENT_WRITER_PROCESSOR_CONCURRENCY") end)

      assert Config.load().processor_concurrency == 20
    end

    test "ack_wait is configured in seconds and stored as nanoseconds" do
      System.put_env("EVENT_WRITER_ACK_WAIT_SECONDS", "90")
      on_exit(fn -> System.delete_env("EVENT_WRITER_ACK_WAIT_SECONDS") end)

      assert Config.load().ack_wait_ns == 90_000_000_000
    end

    test "max_deliver is tunable from the environment" do
      System.put_env("EVENT_WRITER_MAX_DELIVER", "3")
      on_exit(fn -> System.delete_env("EVENT_WRITER_MAX_DELIVER") end)

      assert Config.load().max_deliver == 3
    end

    test "invalid or non-positive env values fall back to safe defaults" do
      System.put_env("EVENT_WRITER_MAX_ACK_PENDING", "0")
      System.put_env("EVENT_WRITER_PROCESSOR_CONCURRENCY", "not-a-number")

      on_exit(fn ->
        System.delete_env("EVENT_WRITER_MAX_ACK_PENDING")
        System.delete_env("EVENT_WRITER_PROCESSOR_CONCURRENCY")
      end)

      config = Config.load()
      assert config.max_ack_pending == 256
      assert config.processor_concurrency == 10
    end
  end

  defp creds(jwt, seed), do: jwt_block(jwt) <> "\n" <> seed_block(seed)

  defp jwt_block(jwt) do
    "-----BEGIN NATS USER JWT-----\n#{jwt}\n------END NATS USER JWT------\n"
  end

  defp seed_block(seed) do
    "-----BEGIN USER NKEY SEED-----\n#{seed}\n------END USER NKEY SEED------\n"
  end

  defp user_jwt(user) do
    {:ok, account} =
      NKEYS.Keypair.from_seed(CertificateAuthorizationToken.new_key(:account).seed)

    claims = %{
      "iss" => NKEYS.Keypair.public_key(account),
      "sub" => user.public_key,
      "nats" => %{"type" => "user", "version" => 2}
    }

    unsigned =
      Enum.map_join([%{"typ" => "JWT", "alg" => "ed25519-nkey"}, claims], ".", fn part ->
        part |> Jason.encode!() |> Base.url_encode64(padding: false)
      end)

    signature = account |> NKEYS.Keypair.sign(unsigned) |> Base.url_encode64(padding: false)
    unsigned <> "." <> signature
  end
end
