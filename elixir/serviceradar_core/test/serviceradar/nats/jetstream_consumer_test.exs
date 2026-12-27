defmodule ServiceRadar.NATS.JetstreamConsumerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.NATS.JetstreamConsumer

  defmodule FakeJetStream do
    @moduledoc false
    # A Gnat connection stand-in holding streams in memory. Like JetStream, it
    # refuses a stream config whose subjects another stream already owns
    # (err_code 10065), which is what an explicit flows target runs into.

    use GenServer

    def start_link(streams), do: GenServer.start_link(__MODULE__, streams)
    def streams(conn), do: GenServer.call(conn, :streams)

    @impl true
    def init(streams), do: {:ok, streams}

    @impl true
    def handle_call(:streams, _from, streams), do: {:reply, streams, streams}

    def handle_call({:request, request}, _from, streams) do
      %{recipient: recipient, topic: topic, body: body} = request
      {reply, streams} = respond(topic, body, streams)
      inbox = "_INBOX.fake.#{System.unique_integer([:positive])}"
      send(recipient, {:msg, %{topic: inbox, body: Jason.encode!(reply)}})
      {:reply, {:ok, inbox}, streams}
    end

    def handle_call({:unsub, _sid, _opts}, _from, streams), do: {:reply, :ok, streams}

    defp respond("$JS.API.STREAM.NAMES", body, streams) do
      {reason, streams} = Map.pop(streams, :names_error)

      if reason == nil do
        %{"subject" => subject} = Jason.decode!(body)

        names =
          for {name, %{"subjects" => subjects}} <- streams,
              Enum.any?(subjects, &Config.nats_filter_covers?(&1, subject)),
              do: name

        {%{"streams" => names}, streams}
      else
        {%{"error" => %{"code" => 503, "description" => "stream names unavailable"}}, streams}
      end
    end

    defp respond("$JS.API.STREAM.INFO." <> name, _body, streams) do
      case Map.fetch(streams, name) do
        {:ok, stream} -> {info(name, stream), streams}
        :error -> {not_found(), streams}
      end
    end

    defp respond("$JS.API.STREAM.CREATE." <> name, body, streams) do
      config = Jason.decode!(body)

      cond do
        Map.has_key?(streams, name) ->
          {error(10_058, "stream name already in use"), streams}

        overlaps?(streams, name, config["subjects"]) ->
          {error(10_065, "subjects overlap with an existing stream"), streams}

        true ->
          stream =
            config
            |> Map.delete("name")
            |> Map.put_new("num_replicas", 1)
            |> Map.put("messages", 0)

          {info(name, stream), Map.put(streams, name, stream)}
      end
    end

    defp respond("$JS.API.STREAM.UPDATE." <> name, body, streams) do
      config = Jason.decode!(body)

      if overlaps?(streams, name, config["subjects"]) do
        {error(10_065, "subjects overlap with an existing stream"), streams}
      else
        updated =
          streams
          |> Map.get(name, %{})
          |> Map.merge(Map.delete(config, "name"))
          |> Map.put_new("num_replicas", 1)

        streams = Map.put(streams, name, updated)

        {info(name, streams[name]), streams}
      end
    end

    defp respond("$JS.API.STREAM.DELETE." <> name, _body, streams) do
      if Map.has_key?(streams, name),
        do: {%{"success" => true}, Map.delete(streams, name)},
        else: {not_found(), streams}
    end

    defp respond("$JS.API.CONSUMER.INFO." <> _rest, _body, streams),
      do: {%{"error" => %{"code" => 404, "description" => "consumer not found"}}, streams}

    defp respond("$JS.API.CONSUMER.DURABLE.CREATE." <> _rest, body, streams),
      do: {%{"config" => Jason.decode!(body)["config"]}, streams}

    defp overlaps?(streams, name, subjects) do
      Enum.any?(streams, fn {other, %{"subjects" => owned}} ->
        other != name and
          Enum.any?(subjects, fn subject ->
            Enum.any?(
              owned,
              &(Config.nats_filter_covers?(&1, subject) or Config.nats_filter_covers?(subject, &1))
            )
          end)
      end)
    end

    defp info(name, %{"messages" => messages} = stream) do
      config =
        stream
        |> Map.delete("messages")
        |> Map.put("name", name)
        |> Map.put_new("num_replicas", 1)

      %{
        "config" => config,
        "state" => %{"messages" => messages, "bytes" => 0}
      }
    end

    defp error(err_code, description),
      do: %{"error" => %{"code" => 400, "err_code" => err_code, "description" => description}}

    defp not_found, do: %{"error" => %{"code" => 404, "description" => "stream not found"}}
  end

  test "reconciled stream payload replaces narrower metric subjects with metrics wildcard" do
    config = %{
      "name" => "metrics",
      "subjects" => ["metrics.sysmon.*"],
      "retention" => "limits",
      "storage" => "file",
      "discard" => "old"
    }

    assert {:ok, payload} =
             JetstreamConsumer.reconciled_stream_payload(config, "metrics", "metrics.>",
               stream_max_age: 1_800_000_000_000,
               stream_max_bytes: 1_073_741_824
             )

    assert payload["subjects"] == ["metrics.>"]
    assert payload["max_age"] == 1_800_000_000_000
    assert payload["max_bytes"] == 1_073_741_824
    assert payload["retention"] == "limits"
    assert payload["storage"] == "file"
    assert payload["discard"] == "old"
  end

  test "reconciled stream payload can skip shape thrash when collector owns retention" do
    config = %{
      "name" => "flows",
      "subjects" => ["flows.raw.sflow"],
      "max_age" => 7_200_000_000_000,
      "max_bytes" => 8_589_934_592,
      "num_replicas" => 3
    }

    assert {:ok, payload} =
             JetstreamConsumer.reconciled_stream_payload(
               config,
               "flows",
               "flows.raw.netflow",
               reconcile_stream_shape: false,
               stream_max_bytes: 53_687_091_200,
               stream_max_age: 21_600_000_000_000,
               stream_replicas: 1
             )

    assert payload["subjects"] == ["flows.raw.sflow", "flows.raw.netflow"]
    # Collector-owned limits must remain untouched.
    assert payload["max_bytes"] == 8_589_934_592
    assert payload["max_age"] == 7_200_000_000_000
    assert payload["num_replicas"] == 3
  end

  test "reconciled stream payload preserves existing limits when no replacement is configured" do
    config = %{
      "name" => "metrics",
      "subjects" => ["metrics.>"],
      "max_age" => 1_800_000_000_000,
      "max_bytes" => 1_073_741_824,
      "num_replicas" => 3
    }

    assert {:ok, payload} =
             JetstreamConsumer.reconciled_stream_payload(
               config,
               "metrics",
               "metrics.snmp.>",
               []
             )

    assert payload["subjects"] == ["metrics.>"]
    assert payload["max_age"] == 1_800_000_000_000
    assert payload["max_bytes"] == 1_073_741_824
    assert payload["num_replicas"] == 3
  end

  test "reconciled stream payload preserves existing limits when replacement options are nil" do
    config = %{
      "name" => "events",
      "subjects" => ["events.>"],
      "retention" => "limits",
      "storage" => "file",
      "discard" => "old",
      "num_replicas" => 3,
      "max_age" => 604_800_000_000_000,
      "max_bytes" => 10_737_418_240
    }

    assert {:ok, payload} =
             JetstreamConsumer.reconciled_stream_payload(
               config,
               "events",
               "events.anomaly.metrics.>",
               stream_retention: nil,
               stream_storage: nil,
               stream_discard: nil,
               stream_replicas: nil,
               stream_max_age: nil,
               stream_max_bytes: nil
             )

    assert payload["subjects"] == ["events.>"]
    assert payload["retention"] == "limits"
    assert payload["storage"] == "file"
    assert payload["discard"] == "old"
    assert payload["num_replicas"] == 3
    assert payload["max_age"] == 604_800_000_000_000
    assert payload["max_bytes"] == 10_737_418_240
  end

  test "scoped stream opts keep shape options for the requested stream" do
    opts = [
      stream_name: "analytics_predictions",
      stream_retention: "limits",
      stream_max_bytes: 1_073_741_824
    ]

    assert JetstreamConsumer.scoped_stream_opts(opts, "analytics_predictions") == opts
  end

  test "scoped stream opts keep shape options when only stream-name case normalization differs" do
    opts = [stream_name: "EVENTS", stream_retention: "limits", stream_max_bytes: 8_589_934_592]

    assert JetstreamConsumer.scoped_stream_opts(opts, "events") == opts
  end

  test "scoped stream opts drop shape options when discovery resolved a different stream" do
    opts = [
      stream_name: "analytics_predictions",
      consumer_name: "serviceradar-event-writer-analytics-predictions",
      filter_subject: "signals.analytics.predictions.>",
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_replicas: 1,
      stream_max_bytes: 1_073_741_824,
      stream_max_age: 86_400_000_000_000,
      stream_duplicate_window: 120_000_000_000
    ]

    scoped = JetstreamConsumer.scoped_stream_opts(opts, "events")

    assert Keyword.get(scoped, :stream_name) == "analytics_predictions"

    assert Keyword.get(scoped, :consumer_name) ==
             "serviceradar-event-writer-analytics-predictions"

    assert Keyword.get(scoped, :filter_subject) == "signals.analytics.predictions.>"

    for shape_opt <- [
          :stream_retention,
          :stream_storage,
          :stream_discard,
          :stream_replicas,
          :stream_max_bytes,
          :stream_max_age,
          :stream_duplicate_window
        ] do
      refute Keyword.has_key?(scoped, shape_opt),
             "expected #{inspect(shape_opt)} to be dropped for the fallback stream"
    end
  end

  test "scoped stream opts keep shape options when no stream was requested" do
    opts = [stream_max_bytes: 1_073_741_824]

    assert JetstreamConsumer.scoped_stream_opts(opts, "sflow_raw") == opts
  end

  test "normalized subjects keeps non-overlapping subjects" do
    assert JetstreamConsumer.normalized_subjects(["metrics.sysmon.*"], "metrics.snmp.>") ==
             ["metrics.sysmon.*", "metrics.snmp.>"]
  end

  test "normalized subjects treats tail wildcard as one-or-more trailing tokens" do
    assert JetstreamConsumer.normalized_subjects(["events.>"], "events.test") == ["events.>"]

    assert JetstreamConsumer.normalized_subjects(["events.>"], "events") == [
             "events.>",
             "events"
           ]
  end

  test "consumer payload carries declared durable config for create and update" do
    payload =
      JetstreamConsumer.consumer_payload(
        "events",
        "serviceradar-event-writer-ANALYTICS_PREDICTIONS",
        "signals.analytics.predictions.>",
        description: "analytics predictions",
        deliver_policy: :all,
        max_deliver: 5,
        deliver_subject: "_INBOX.analytics_predictions"
      )

    assert payload.stream_name == "events"
    assert payload.config.durable_name == "serviceradar-event-writer-ANALYTICS_PREDICTIONS"
    assert payload.config.filter_subject == "signals.analytics.predictions.>"
    assert payload.config.description == "analytics predictions"
    assert payload.config.deliver_policy == :all
    assert payload.config.max_deliver == 5
    assert payload.config.deliver_subject == "_INBOX.analytics_predictions"
  end

  test "consumer payload omits deliver_subject for pull durable consumers" do
    payload =
      JetstreamConsumer.consumer_payload(
        "metrics",
        "serviceradar-event-writer-metrics",
        "metrics.>",
        description: "metrics pull consumer",
        deliver_policy: :all,
        ack_wait: 120_000_000_000,
        max_ack_pending: 256,
        max_deliver: 5
      )

    assert payload.stream_name == "metrics"
    assert payload.config.durable_name == "serviceradar-event-writer-metrics"
    assert payload.config.filter_subject == "metrics.>"
    assert payload.config.description == "metrics pull consumer"
    assert payload.config.ack_wait == 120_000_000_000
    assert payload.config.max_ack_pending == 256
    assert payload.config.max_deliver == 5
    refute Map.has_key?(payload.config, :deliver_subject)
  end

  test "subject overlap errors are recognized by err_code and description" do
    assert JetstreamConsumer.subject_overlap_error?(%{
             "code" => 400,
             "err_code" => 10_065,
             "description" => "subjects overlap with an existing stream"
           })

    assert JetstreamConsumer.subject_overlap_error?(%{"err_code" => 10_065})
    assert JetstreamConsumer.subject_overlap_error?("subjects overlap with an existing stream")

    refute JetstreamConsumer.subject_overlap_error?(%{
             "code" => 400,
             "err_code" => 10_058,
             "description" => "stream name already in use"
           })

    refute JetstreamConsumer.subject_overlap_error?(:timeout)
  end

  test "flows.raw subjects bind to the dedicated flows stream even when fallback is off" do
    assert JetstreamConsumer.choose_requested_or_first_stream(
             "SFLOW_RAW",
             "flows.raw.sflow",
             ["flows", "events"],
             false
           ) == {:ok, "flows"}

    assert JetstreamConsumer.choose_requested_or_first_stream(
             "flows",
             "flows.raw.netflow",
             ["flows"],
             false
           ) == {:ok, "flows"}
  end

  test "flow cutover does not bind live consumers onto events" do
    assert JetstreamConsumer.choose_requested_or_first_stream(
             "flows",
             "flows.raw.sflow",
             ["events"],
             false
           ) == {:ok, "flows"}
  end

  test "discovery failure creates the configured stream name without folding its case" do
    conn = start_supervised!({FakeJetStream, %{names_error: :timeout}})

    assert {:ok, %{stream_name: "TELEMETRY_EDGE_RECORD_V1_BULK"}} =
             ensure_edge_record_consumer(conn)

    streams = FakeJetStream.streams(conn)
    assert Map.has_key?(streams, "TELEMETRY_EDGE_RECORD_V1_BULK")
    refute Map.has_key?(streams, "telemetry_edge_record_v1_bulk")
  end

  test "an empty discovery result still creates the configured stream name" do
    conn = start_supervised!({FakeJetStream, %{}})

    assert {:ok, %{stream_name: "TELEMETRY_EDGE_RECORD_V1_BULK"}} =
             ensure_edge_record_consumer(conn)

    streams = FakeJetStream.streams(conn)
    assert Map.has_key?(streams, "TELEMETRY_EDGE_RECORD_V1_BULK")
    assert streams["TELEMETRY_EDGE_RECORD_V1_BULK"]["num_replicas"] == 3
  end

  test "reconciles an existing R1 edge record stream to R3" do
    conn =
      start_supervised!(
        {FakeJetStream,
         %{
           "TELEMETRY_EDGE_RECORD_V1_BULK" => %{
             "subjects" => ["telemetry.edge-record.v1.bulk.>"],
             "num_replicas" => 1,
             "messages" => 52
           }
         }}
      )

    assert {:ok, %{stream_name: "TELEMETRY_EDGE_RECORD_V1_BULK"}} =
             ensure_edge_record_consumer(conn)

    streams = FakeJetStream.streams(conn)
    assert streams["TELEMETRY_EDGE_RECORD_V1_BULK"]["num_replicas"] == 3
    assert streams["TELEMETRY_EDGE_RECORD_V1_BULK"]["messages"] == 52
  end

  test "edge record upgrades an existing stream from discard old and 24h max_age to discard new and no max_age" do
    conn =
      start_supervised!(
        {FakeJetStream,
         %{
           "TELEMETRY_EDGE_RECORD_V1_BULK" => %{
             "subjects" => ["telemetry.edge-record.v1.bulk.>"],
             "retention" => "limits",
             "storage" => "file",
             "discard" => "old",
             "num_replicas" => 3,
             "max_bytes" => 1_073_741_824,
             "max_age" => 86_400_000_000_000,
             "duplicate_window" => 86_400_000_000_000,
             "messages" => 14
           }
         }}
      )

    assert {:ok, %{stream_name: "TELEMETRY_EDGE_RECORD_V1_BULK"}} =
             ensure_edge_record_consumer(conn)

    streams = FakeJetStream.streams(conn)
    assert streams["TELEMETRY_EDGE_RECORD_V1_BULK"]["discard"] == "new"
    assert streams["TELEMETRY_EDGE_RECORD_V1_BULK"]["retention"] == "workqueue"
    assert streams["TELEMETRY_EDGE_RECORD_V1_BULK"]["max_age"] == 0
    assert streams["TELEMETRY_EDGE_RECORD_V1_BULK"]["messages"] == 14
  end

  test "a discovered case-variant owner is not adopted in place of the configured stream" do
    conn =
      start_supervised!(
        {FakeJetStream,
         %{
           "telemetry_edge_record_v1_bulk" => %{
             "subjects" => ["telemetry.edge-record.v1.bulk.>"],
             "messages" => 0
           }
         }}
      )

    assert {:error, %{"err_code" => 10_065}} = ensure_edge_record_consumer(conn)

    streams = FakeJetStream.streams(conn)
    assert Map.has_key?(streams, "telemetry_edge_record_v1_bulk")
    refute Map.has_key?(streams, "TELEMETRY_EDGE_RECORD_V1_BULK")
  end

  test "edge record refuses a case-variant and any other owner of its subject" do
    stream = Config.edge_record_stream()
    subject = stream.subject
    expected = Config.jetstream_stream_name(stream)

    conn =
      start_supervised!(
        {FakeJetStream,
         %{
           "telemetry_edge_record_v1_bulk" => %{
             "subjects" => [subject],
             "messages" => 0
           },
           "events" => %{
             "subjects" => [subject],
             "messages" => 1
           }
         }}
      )

    assert {:error, %{"err_code" => 10_065}} = ensure_edge_record_consumer(conn)

    streams = FakeJetStream.streams(conn)
    assert Map.has_key?(streams, "telemetry_edge_record_v1_bulk")
    assert Map.has_key?(streams, "events")
    refute Map.has_key?(streams, expected)

    assert :ok = ConsumerSetup.validate_resolved_stream(stream, expected)

    assert {:error,
            {:unexpected_stream, expected: ^expected, resolved: "telemetry_edge_record_v1_bulk"}} =
             ConsumerSetup.validate_resolved_stream(stream, "telemetry_edge_record_v1_bulk")

    assert {:error, {:unexpected_stream, expected: ^expected, resolved: "events"}} =
             ConsumerSetup.validate_resolved_stream(stream, "events")

    flow = Enum.find(Config.default_flow_streams(), &(&1.name == "NETFLOW_RAW"))

    assert {:error, {:unexpected_stream, expected: "flows", resolved: "events"}} =
             ConsumerSetup.validate_resolved_stream(flow, "events")

    inventory = Enum.find(Config.default_streams(), &(&1.name == "K8S_INVENTORY"))
    assert :ok = ConsumerSetup.validate_resolved_stream(inventory, "events")
  end

  test "a subject no stream owns is an empty discovery result, not a discovery error" do
    # nats-server encodes "no stream owns this subject" as `"streams": null`.
    assert JetstreamConsumer.stream_names_reply(
             {:ok,
              %{"type" => "io.nats.jetstream.api.v1.stream_names_response", "streams" => nil}}
           ) == {:ok, []}

    assert JetstreamConsumer.stream_names_reply({:ok, %{"streams" => ["events", 7]}}) ==
             {:ok, ["events"]}

    assert {:error, {:unexpected_stream_names_response, _}} =
             JetstreamConsumer.stream_names_reply({:ok, %{"total" => 0}})

    assert JetstreamConsumer.stream_names_reply({:error, :timeout}) == {:error, :timeout}
  end

  test "overlap fallback re-resolves onto the stream owning the subject" do
    assert JetstreamConsumer.overlap_fallback_stream({:ok, ["events"]}, "analytics_predictions") ==
             {:ok, "events"}

    assert JetstreamConsumer.overlap_fallback_stream(
             {:ok, ["analytics_predictions", "events"]},
             "analytics_predictions"
           ) == {:ok, "events"}

    assert JetstreamConsumer.overlap_fallback_stream(
             {:ok, ["arancini_causal"]},
             "ARANCINI_CAUSAL"
           ) == {:ok, "arancini_causal"}

    assert JetstreamConsumer.choose_requested_or_first_stream(
             "ARANCINI_CAUSAL",
             "arancini.updates.>",
             ["arancini_causal"],
             true
           ) == {:ok, "arancini_causal"}
  end

  test "overlap fallback keeps the original error when discovery finds no other stream" do
    assert JetstreamConsumer.overlap_fallback_stream({:ok, []}, "analytics_predictions") ==
             :error

    assert JetstreamConsumer.overlap_fallback_stream(
             {:ok, ["analytics_predictions"]},
             "analytics_predictions"
           ) == :error

    assert JetstreamConsumer.overlap_fallback_stream({:error, :timeout}, "analytics_predictions") ==
             :error
  end

  test "immutable push pull consumer shape errors require durable recreation" do
    assert JetstreamConsumer.immutable_consumer_shape_error?(
             "can not update push consumer to pull based"
           )

    assert JetstreamConsumer.immutable_consumer_shape_error?(
             "can not update pull consumer to push based"
           )

    refute JetstreamConsumer.immutable_consumer_shape_error?("consumer already exists")
  end

  test "consumer_payload omits deliver_policy when unset" do
    payload =
      JetstreamConsumer.consumer_payload(
        "events",
        "serviceradar-event-writer-netflow-raw",
        "flows.raw.netflow",
        ack_policy: :explicit
      )

    refute Map.has_key?(payload.config, :deliver_policy)
    refute Map.has_key?(payload.config, "deliver_policy")
  end

  test "consumer_payload includes explicit deliver_policy for create" do
    payload =
      JetstreamConsumer.consumer_payload(
        "events",
        "serviceradar-event-writer-netflow-raw",
        "flows.raw.netflow",
        deliver_policy: :new
      )

    assert payload.config[:deliver_policy] == :new or payload.config["deliver_policy"] == :new
  end

  test "consumer payload preserves an explicit by-start-sequence cursor" do
    payload =
      JetstreamConsumer.consumer_payload(
        "NOTIFICATIONS",
        "sr-firehose-v2-client",
        "notifications.stream",
        deliver_policy: :by_start_sequence,
        opt_start_seq: 42
      )

    assert payload.config.deliver_policy == :by_start_sequence
    assert payload.config.opt_start_seq == 42
  end

  test "deliver_policy_immutable_error? matches NATS 10012" do
    assert JetstreamConsumer.deliver_policy_immutable_error?(%{"err_code" => 10_012})
    assert JetstreamConsumer.deliver_policy_immutable_error?("deliver policy can not be updated")
  end

  describe "serviceradar.owner claim (design D6)" do
    # What EventWriter's `events` consumers ask for: the fallback shape plus the
    # `event-writer` claim. The legacy default reconciled this shape onto the
    # shared stream no matter who owned it.
    @claim_opts [
      stream_owner_claim: "event-writer",
      stream_retention: "limits",
      stream_discard: "old",
      stream_replicas: 1,
      stream_max_bytes: 2_147_483_648,
      stream_max_age: 86_400_000_000_000
    ]

    @collector_events %{
      "name" => "events",
      "subjects" => ["events.>"],
      "retention" => "limits",
      "discard" => "old",
      "num_replicas" => 3,
      "max_bytes" => 4_294_967_296,
      "max_age" => 1_800_000_000_000,
      "metadata" => %{"serviceradar.owner" => "otel-log-collector"}
    }

    test "a stream claimed by a collector only gets its subjects merged" do
      assert {:ok, payload} =
               JetstreamConsumer.reconciled_stream_payload(
                 @collector_events,
                 "events",
                 "logs.>",
                 @claim_opts
               )

      assert payload["subjects"] == ["events.>", "logs.>"]
      assert payload["max_bytes"] == 4_294_967_296
      assert payload["num_replicas"] == 3
      assert payload["max_age"] == 1_800_000_000_000
      assert JetstreamConsumer.stream_owner(payload) == "otel-log-collector"
    end

    test "a legacy stream with no claim only gets its subjects merged" do
      legacy = Map.delete(@collector_events, "metadata")

      assert {:ok, payload} =
               JetstreamConsumer.reconciled_stream_payload(
                 legacy,
                 "events",
                 "logs.>",
                 @claim_opts
               )

      assert payload["subjects"] == ["events.>", "logs.>"]
      assert payload["max_bytes"] == 4_294_967_296
      assert payload["num_replicas"] == 3
      assert JetstreamConsumer.stream_owner(payload) == nil
    end

    test "a stream carrying the caller's own claim is reconciled to its shape" do
      claimed = JetstreamConsumer.put_stream_owner(@collector_events, "event-writer")

      assert {:ok, payload} =
               JetstreamConsumer.reconciled_stream_payload(
                 claimed,
                 "events",
                 "logs.>",
                 @claim_opts
               )

      assert payload["max_bytes"] == 2_147_483_648
      assert payload["num_replicas"] == 1
      assert payload["max_age"] == 86_400_000_000_000
      assert JetstreamConsumer.stream_owner(payload) == "event-writer"
    end

    test "the claim is never stamped onto a stream discovery resolved onto" do
      opts = [stream_name: "ARANCINI_CAUSAL"] ++ @claim_opts
      scoped = JetstreamConsumer.scoped_stream_opts(opts, "events")

      refute Keyword.has_key?(scoped, :stream_owner_claim)
    end

    test "put_stream_owner keeps other metadata keys" do
      config = %{"metadata" => %{"team" => "ops", "serviceradar.owner" => "bmp-collector"}}

      assert JetstreamConsumer.put_stream_owner(config, "event-writer")["metadata"] == %{
               "team" => "ops",
               "serviceradar.owner" => "event-writer"
             }
    end
  end

  describe "reconcile by discard policy" do
    test "a discard-old stream is shrunk below its stored bytes and the eviction is logged" do
      config = %{"discard" => "old", "max_bytes" => 10_737_418_240}
      payload = %{config | "max_bytes" => 1_073_741_824}
      stored = 9_000_000_000

      assert JetstreamConsumer.hold_discard_new_max_bytes("flows", config, payload, stored) ==
               payload

      line = JetstreamConsumer.describe_shape_change("flows", config, payload, stored)
      assert line =~ "max_bytes 10737418240 -> 1073741824"
      assert line =~ "evicts the oldest messages"
    end

    test "a discard-new stream keeps max_bytes when its stored bytes do not fit the cap" do
      config = %{"discard" => "new", "max_bytes" => 10_737_418_240}
      payload = %{config | "max_bytes" => 4_294_967_296}

      stored = 6_442_450_944
      held = JetstreamConsumer.hold_discard_new_max_bytes("state", config, payload, stored)

      assert held["max_bytes"] == 10_737_418_240
      assert JetstreamConsumer.describe_shape_change("state", config, held, 0) == nil
    end

    test "a discard-new stream whose data fits takes the cap" do
      config = %{"discard" => "new", "max_bytes" => 10_737_418_240}
      payload = %{config | "max_bytes" => 4_294_967_296}

      assert JetstreamConsumer.hold_discard_new_max_bytes("state", config, payload, 1_000) ==
               payload
    end
  end

  # An older release left per-protocol flow streams owning flows.raw.* subjects.
  # The flow consumers target the dedicated `flows` stream with fallback off, so
  # an empty leftover kept them down for good, retrying every minute.
  describe "a legacy flow stream owning an explicit flows subject" do
    test "is released when empty, and the subject lands on the flows stream" do
      conn = start_fake!(%{"netflow_raw" => stream(["flows.raw.netflow"], 0)})

      log =
        capture_log(fn ->
          assert {:ok, %{stream_name: "flows"}} = ensure_flow_consumer(conn, "flows.raw.netflow")
        end)

      streams = FakeJetStream.streams(conn)
      refute Map.has_key?(streams, "netflow_raw")
      assert "flows.raw.netflow" in streams["flows"]["subjects"]
      assert "flows.attribution.observations" in streams["flows"]["subjects"]
      assert log =~ "Released empty legacy flow stream"
    end

    test "is kept when it holds messages, and the overlap error stands" do
      conn = start_fake!(%{"sflow_raw" => stream(["flows.raw.sflow"], 5)})

      log =
        capture_log(fn ->
          assert {:error, %{"err_code" => 10_065}} = ensure_flow_consumer(conn, "flows.raw.sflow")
        end)

      assert Map.has_key?(FakeJetStream.streams(conn), "sflow_raw")
      assert log =~ "refusing fallback"
    end

    test "is kept when it owns more than concrete raw flow subjects" do
      conn = start_fake!(%{"netflow_raw" => stream(["flows.raw.netflow", "telemetry.raw"], 0)})

      assert {:error, %{"err_code" => 10_065}} =
               ensure_flow_consumer_quietly(conn, "flows.raw.netflow")

      assert Map.has_key?(FakeJetStream.streams(conn), "netflow_raw")
    end

    test "an empty owner that is not a legacy flow stream is never released" do
      conn = start_fake!(%{"events" => stream(["flows.raw.netflow", "events.>"], 0)})

      assert {:error, %{"err_code" => 10_065}} =
               ensure_flow_consumer_quietly(conn, "flows.raw.netflow")

      assert Map.has_key?(FakeJetStream.streams(conn), "events")
    end
  end

  describe "bind_durable/2 readiness ordering" do
    test "reports stream_not_ready before the stream exists and durable_not_ready once it does" do
      opts = [
        stream_name: "TELEMETRY_EDGE_RECORD_RECOVERY_V1",
        consumer_name: "serviceradar-event-writer-edge-record-recovery",
        filter_subject: "telemetry.edge-record-recovery.v1",
        allow_stream_fallback: false
      ]

      missing_stream_conn = start_supervised!({FakeJetStream, %{}}, id: :missing_stream)

      assert JetstreamConsumer.bind_durable(missing_stream_conn, opts) ==
               {:error, {:stream_not_ready, "TELEMETRY_EDGE_RECORD_RECOVERY_V1"}}

      existing_stream_conn =
        start_supervised!(
          {FakeJetStream,
           %{
             "TELEMETRY_EDGE_RECORD_RECOVERY_V1" =>
               stream(["telemetry.edge-record-recovery.v1"], 0)
           }},
          id: :existing_stream
        )

      assert JetstreamConsumer.bind_durable(existing_stream_conn, opts) ==
               {:error, {:durable_not_ready, "TELEMETRY_EDGE_RECORD_RECOVERY_V1"}}
    end
  end

  describe "stream_sources reconciliation and source status extraction" do
    test "normalize_stream_sources sorts deterministically and drops invalid entries" do
      sources = [
        %{name: "events", external: %{api: "$JS.edge_b.API"}},
        %{"name" => "events", "external" => %{"api" => "$JS.edge_a.API"}},
        %{"name" => ""}
      ]

      assert JetstreamConsumer.normalize_stream_sources(sources) == [
               %{"name" => "events", "external" => %{"api" => "$JS.edge_a.API"}},
               %{"name" => "events", "external" => %{"api" => "$JS.edge_b.API"}}
             ]
    end

    test "reconciled_stream_payload sets stream_sources and clears them when explicitly empty" do
      config = %{"name" => "events", "subjects" => ["events.>"]}
      source = %{name: "events", external: %{api: "$JS.edge_001.API"}}

      assert {:ok, payload} =
               JetstreamConsumer.reconciled_stream_payload(config, "events", "events.>",
                 stream_sources: [source]
               )

      assert payload["sources"] == [
               %{"name" => "events", "external" => %{"api" => "$JS.edge_001.API"}}
             ]

      assert {:ok, cleared} =
               JetstreamConsumer.reconciled_stream_payload(payload, "events", "events.>",
                 stream_sources: []
               )

      assert cleared["sources"] == []
      assert JetstreamConsumer.describe_shape_change("events", payload, cleared, 0) =~ "sources"
    end

    test "update_stream_if_changed skips equivalent reordered or empty sources" do
      parent = self()

      request = fn topic, body ->
        send(parent, {:js_update, topic, body})
        {:ok, %{"config" => Jason.decode!(body)}}
      end

      config = %{
        "name" => "events",
        "sources" => [
          %{"name" => "events", "external" => %{"api" => "$JS.edge_b.API"}},
          %{"name" => "events", "external" => %{"api" => "$JS.edge_a.API"}}
        ]
      }

      reordered = %{
        "name" => "events",
        "sources" => Enum.reverse(config["sources"])
      }

      assert :ok =
               JetstreamConsumer.update_stream_if_changed(request, "events", config, reordered, 0)

      refute_received {:js_update, _, _}

      no_sources_config = %{"name" => "events"}
      empty_sources_payload = %{"name" => "events", "sources" => []}

      assert :ok =
               JetstreamConsumer.update_stream_if_changed(
                 request,
                 "events",
                 no_sources_config,
                 empty_sources_payload,
                 0
               )

      refute_received {:js_update, _, _}

      added = %{"name" => "events", "sources" => [hd(config["sources"])]}

      assert :ok =
               JetstreamConsumer.update_stream_if_changed(
                 request,
                 "events",
                 no_sources_config,
                 added,
                 0
               )

      assert_received {:js_update, "$JS.API.STREAM.UPDATE.events", _}
    end

    test "extract_source_statuses and stream_info_with_sources report lag, active, error, and api" do
      info = %{
        "config" => %{"name" => "events", "subjects" => ["events.>"]},
        "state" => %{"bytes" => 512},
        "sources" => [
          %{
            "name" => "events",
            "lag" => 7,
            "active" => 123_456,
            "error" => %{"code" => 503, "description" => "no responders"},
            "external" => %{"api" => "$JS.edge_001.API", "deliver" => "_INBOX.deliver"}
          }
        ]
      }

      request = fn "$JS.API.STREAM.INFO.events", "" -> {:ok, info} end

      assert {:ok, config, 512, [status]} =
               JetstreamConsumer.stream_info_with_sources(request, "events")

      assert config["name"] == "events"

      assert status == %{
               name: "events",
               lag: 7,
               active: 123_456,
               error: %{"code" => 503, "description" => "no responders"},
               external: %{"api" => "$JS.edge_001.API", "deliver" => "_INBOX.deliver"}
             }

      assert {:ok, [^status]} = JetstreamConsumer.stream_source_statuses(request, "events")
    end
  end

  defp start_fake!(legacy) do
    flows = %{"flows" => stream(["flows.attribution.observations"], 0)}
    start_supervised!({FakeJetStream, Map.merge(flows, legacy)})
  end

  defp stream(subjects, messages), do: %{"subjects" => subjects, "messages" => messages}

  defp ensure_edge_record_consumer(conn) do
    stream = Config.edge_record_stream()

    JetstreamConsumer.ensure_durable(
      conn,
      ConsumerReconciler.ensure_opts(Config.load(), stream)
    )
  end

  defp ensure_flow_consumer(conn, subject) do
    JetstreamConsumer.ensure_durable(conn,
      stream_name: "flows",
      filter_subject: subject,
      consumer_name: "flow-test-consumer",
      allow_stream_fallback: false
    )
  end

  defp ensure_flow_consumer_quietly(conn, subject) do
    parent = self()
    capture_log(fn -> send(parent, {:ensured, ensure_flow_consumer(conn, subject)}) end)
    assert_received {:ensured, result}
    result
  end
end
