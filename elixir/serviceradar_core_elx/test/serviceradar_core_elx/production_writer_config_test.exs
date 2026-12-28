defmodule ServiceRadarCoreElx.ProductionWriterConfigTest do
  use ServiceRadarCoreElx.ProductionConfigCase, async: false

  alias ServiceRadar.EventWriter.Config, as: EventWriterConfig

  test "prod EventWriter consumes analytics verdicts from the dedicated retention stream" do
    predictions = Enum.find(read_prod_event_writer_streams(), &(&1.name == "ANALYTICS_PREDICTIONS"))

    assert predictions, "missing ANALYTICS_PREDICTIONS EventWriter stream entry"

    # The release runtime.exs must splice the shared definition verbatim.
    assert predictions == EventWriterConfig.analytics_predictions_stream()

    assert predictions.stream_name == "analytics_predictions"
    assert predictions.subject == "signals.analytics.predictions.>"

    # Verdicts must survive core outages >30m: the shared events stream's
    # MaxAge is pinned to 30m by the otel collector, so the dedicated stream
    # carries its own bounded discard-old retention (1 GiB / 24h in ns).
    assert predictions.stream_retention == "limits"
    assert predictions.stream_storage == "file"
    assert predictions.stream_discard == "old"
    assert predictions.stream_max_bytes == 1_073_741_824
    assert predictions.stream_max_age == 86_400_000_000_000
  end

  # The release list replaces Config.default_streams/0 outright, and nothing
  # but the EventWriter consumer creates these streams: a default stream left
  # out here has no stream in a deployment, so every publish to its subject is
  # refused. MTR_RESULTS and SCAN_RESULTS shipped that way.
  test "prod EventWriter consumes every default EventWriter stream" do
    prod_names = MapSet.new(read_prod_event_writer_streams(), & &1.name)

    missing =
      EventWriterConfig.default_streams()
      |> Enum.map(& &1.name)
      |> Enum.reject(&MapSet.member?(prod_names, &1))

    assert missing == [], "release EventWriter stream list is missing #{inspect(missing)}"
  end

  test "prod EventWriter persists ad-hoc scan and MTR results from their own streams" do
    streams = read_prod_event_writer_streams()

    assert Enum.find(streams, &(&1.name == "SCAN_RESULTS")) ==
             EventWriterConfig.scan_results_stream()

    assert Enum.find(streams, &(&1.name == "MTR_RESULTS")) ==
             EventWriterConfig.mtr_results_stream()
  end

  test "prod EventWriter reads every stream size from the environment" do
    with_env("EVENT_WRITER_ENABLED", "true")
    with_env("NATS_CREDS_FILE", "/run/serviceradar/creds/core.creds")
    with_env("SERVICERADAR_JS_TRIVY_REPORTS_MAX_BYTES", "123456789")
    with_env("SERVICERADAR_JS_ARANCINI_CAUSAL_FALLBACK_MAX_BYTES", "234567890")
    with_env("SERVICERADAR_JS_EVENTS_FALLBACK_REPLICAS", "3")
    # Blank means unset: the chart may render an empty string.
    with_env("SERVICERADAR_JS_FLOWS_FALLBACK_MAX_BYTES", "  ")
    with_env("SERVICERADAR_JS_NOTIFICATIONS_MAX_BYTES", "345678901")

    config = read_prod_config()[:serviceradar_core]
    sizes = config[ServiceRadar.EventWriter][:jetstream_sizes]
    defaults = EventWriterConfig.default_jetstream_sizes()

    assert sizes.max_bytes["trivy_reports"] == 123_456_789
    assert sizes.max_bytes["metrics"] == defaults.max_bytes["metrics"]
    assert sizes.fallbacks["ARANCINI_CAUSAL"].max_bytes == 234_567_890
    assert sizes.fallbacks["events"].replicas == 3
    assert sizes.fallbacks["flows"] == defaults.fallbacks["flows"]

    assert config[ServiceRadar.Notifications.StreamPublisher][:max_bytes] == 345_678_901

    # The shared `events` stream carries no hardcoded size in the release list;
    # its fallback comes from SERVICERADAR_JS_EVENTS_FALLBACK_* instead.
    events = Enum.find(config[ServiceRadar.EventWriter][:streams], &(&1.name == "EVENTS"))
    refute Map.has_key?(events, :stream_max_bytes)
  end

  test "prod boot fails naming an invalid EventWriter stream size variable" do
    with_env("EVENT_WRITER_ENABLED", "true")
    with_env("NATS_CREDS_FILE", "/run/serviceradar/creds/core.creds")

    invalid = [
      {"SERVICERADAR_JS_METRICS_MAX_BYTES", "abc"},
      {"SERVICERADAR_JS_FLOWS_FALLBACK_REPLICAS", "0"},
      {"SERVICERADAR_JS_NOTIFICATIONS_MAX_BYTES", "-1"}
    ]

    for {name, value} <- invalid do
      with_env(name, value)
      error = catch_error(read_prod_config())
      assert Exception.message(error) =~ name
      with_env(name, nil)
    end
  end

  test "prod EventWriter consumes edge records from the stream the gateway publishes to" do
    edge_record = Enum.find(read_prod_event_writer_streams(), &(&1.name == "EDGE_RECORD"))

    # Without this entry the release never creates the stream, and every gateway
    # PubAck request on telemetry.edge-record.v1.bulk.pNN times out.
    assert edge_record, "missing EDGE_RECORD EventWriter stream entry"
    assert edge_record == EventWriterConfig.edge_record_stream()
    assert edge_record.stream_name == "TELEMETRY_EDGE_RECORD_V1_BULK"
    assert edge_record.subject == "telemetry.edge-record.v1.bulk.>"
    assert edge_record.stream_replicas == 3

    # The gateway resolves audit and security-quarantine publications on these streams' PubAcks.
    # Subjects are the nats-tenant-isolation families; the quarantine stream is limits,
    # DiscardNew, and MaxAge disabled so a held record is never aged or evicted.
    streams = read_prod_event_writer_streams()
    audit = Enum.find(streams, &(&1.name == "EDGE_RECORD_AUDIT"))
    quarantine = Enum.find(streams, &(&1.name == "EDGE_RECORD_SECURITY_QUARANTINE"))
    dead_letter = Enum.find(streams, &(&1.name == "EDGE_RECORD_DLQ"))

    assert audit == EventWriterConfig.edge_record_audit_stream()
    assert audit.stream_name == "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK"
    assert audit.subject == "telemetry.edge-record-audit.v1.bulk.>"
    assert audit.stream_replicas == 3

    assert quarantine == EventWriterConfig.edge_record_security_quarantine_stream()
    assert quarantine.stream_name == "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK"
    assert quarantine.subject == "telemetry.edge-record-security-quarantine.v1.bulk.>"
    assert quarantine.stream_replicas == 3
    assert quarantine.stream_retention == "limits"
    assert quarantine.stream_discard == "new"
    assert quarantine.stream_max_age == 0

    # EventWriter copies a record whose projection kept failing here before it ACKs the source.
    assert dead_letter == EventWriterConfig.edge_record_dead_letter_stream()
    assert dead_letter.subject == "telemetry.edge-record-dlq.v1.bulk.>"
  end

  test "prod recovery retains deferred controls without age expiry or a terminal delivery limit" do
    recovery = Enum.find(read_prod_event_writer_streams(), &(&1.name == "EDGE_RECORD_RECOVERY"))

    assert recovery.stream_name == "TELEMETRY_EDGE_RECORD_RECOVERY_V1"
    assert recovery.subject == "telemetry.edge-record-recovery.v1"
    assert recovery.stream_retention == "workqueue"
    assert recovery.stream_discard == "new"
    assert recovery.stream_max_age == 0
    assert recovery.stream_max_bytes > 0
    refute Map.has_key?(recovery, :consumer_max_deliver)
  end

  test "prod EventWriter Falco consumer targets the provisioned events stream" do
    falco = Enum.find(read_prod_event_writer_streams(), &(&1.name == "FALCO"))

    assert falco, "missing FALCO EventWriter stream entry"

    # `falco_events`/`falco.>` never exists on deployments (constant 404
    # polls on demo); the working definition in serviceradar_core and
    # Config.default_streams/0 rides the shared events stream.
    assert falco.stream_name == "events"
    assert falco.subject == "falco.logs"
  end

  defp read_prod_event_writer_streams do
    with_env("EVENT_WRITER_ENABLED", "true")
    with_env("NATS_CREDS_FILE", "/run/serviceradar/creds/core.creds")

    read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter][:streams] || []
  end

  # A default chart install sets only core's NATS_* variables. EventWriter must
  # connect to that server: falling back to localhost leaves the install storing no
  # telemetry at all.
  test "prod EventWriter uses core's NATS connection when EVENT_WRITER_NATS_URL is unset" do
    with_env("EVENT_WRITER_ENABLED", "true")
    with_env("EVENT_WRITER_NATS_URL", nil)
    with_env("EVENT_WRITER_NATS_TLS", nil)
    with_env("EVENT_WRITER_NATS_SERVER_NAME", nil)
    with_env("EVENT_WRITER_NATS_CREDS_FILE", nil)
    with_env("NATS_URL", "tls://nats.example.internal:4223")
    with_env("NATS_TLS", "true")
    with_env("NATS_SERVER_NAME", "nats.example.internal")
    with_env("NATS_CREDS_FILE", "/run/serviceradar/creds/core.creds")

    nats = read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter][:nats]

    assert nats[:host] == "nats.example.internal"
    assert nats[:port] == 4223
    assert nats[:creds_file] == "/run/serviceradar/creds/core.creds"
    assert nats[:tls][:server_name_indication] == ~c"nats.example.internal"
  end

  # A writer pointed at a separate server keeps exactly its own settings: it must not
  # inherit core's TLS or credentials, which belong to a different server.
  test "prod EventWriter keeps its own settings when EVENT_WRITER_NATS_URL is set" do
    with_env("EVENT_WRITER_ENABLED", "true")
    with_env("EVENT_WRITER_NATS_URL", "nats://events.example.internal:4224")
    with_env("EVENT_WRITER_NATS_TLS", nil)
    with_env("EVENT_WRITER_NATS_SERVER_NAME", nil)
    with_env("EVENT_WRITER_NATS_CREDS_FILE", "/run/serviceradar/creds/events.creds")
    with_env("NATS_URL", "tls://nats.example.internal:4223")
    with_env("NATS_TLS", "true")
    with_env("NATS_CREDS_FILE", "/run/serviceradar/creds/core.creds")

    nats = read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter][:nats]

    assert nats[:host] == "events.example.internal"
    assert nats[:port] == 4224
    assert nats[:creds_file] == "/run/serviceradar/creds/events.creds"
    assert nats[:tls] == false
  end

  test "prod EventWriter defaults on when NATS_CREDS_FILE is set and respects explicit false" do
    with_env("EVENT_WRITER_ENABLED", nil)
    with_env("EVENT_WRITER_NATS_URL", nil)
    with_env("EVENT_WRITER_NATS_CREDS_FILE", nil)
    with_env("NATS_URL", "nats://nats:4222")
    with_env("NATS_TLS", "true")
    with_env("NATS_CREDS_FILE", "/etc/serviceradar/creds/platform.creds")

    enabled_cfg = read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter]
    assert enabled_cfg[:enabled] == true
    assert enabled_cfg[:nats][:creds_file] == "/etc/serviceradar/creds/platform.creds"

    with_env("EVENT_WRITER_ENABLED", "false")
    disabled_cfg = read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter]
    assert disabled_cfg == nil

    with_env("EVENT_WRITER_ENABLED", nil)
    with_env("NATS_CREDS_FILE", nil)
    no_creds_cfg = read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter]
    assert no_creds_cfg == nil
  end

  test "prod EventWriter treats whitespace-only credential paths as unset" do
    with_env("EVENT_WRITER_ENABLED", nil)
    with_env("EVENT_WRITER_NATS_CREDS_FILE", " ")

    for {writer_url, core_creds, expected} <- [
          {nil, "/run/serviceradar/creds/core.creds", "/run/serviceradar/creds/core.creds"},
          {nil, " ", nil},
          {"nats://events.example.internal:4224", "/run/serviceradar/creds/core.creds", nil}
        ] do
      with_env("EVENT_WRITER_NATS_URL", writer_url)
      with_env("NATS_CREDS_FILE", core_creds)

      config = read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter]
      assert config[:nats][:creds_file] == expected
      assert config[:enabled] == if(expected, do: true)
    end
  end

  test "prod runtime and the EventWriter supervisor agree on every EVENT_WRITER_ENABLED spelling" do
    with_env("EVENT_WRITER_NATS_URL", nil)
    with_env("EVENT_WRITER_NATS_CREDS_FILE", nil)

    for {flag, enabled?} <- [
          {"true", true},
          {"TRUE", true},
          {"on", true},
          {" Yes ", true},
          {"1", true},
          {"false", false},
          {"off", false},
          {"", false}
        ] do
      with_env("EVENT_WRITER_ENABLED", flag)
      with_env("NATS_CREDS_FILE", "/run/serviceradar/creds/core.creds")

      assert Keyword.has_key?(read_prod_config()[:serviceradar_core], ServiceRadar.EventWriter) == enabled?
      assert EventWriterConfig.enabled?() == enabled?

      with_env("NATS_CREDS_FILE", nil)

      if enabled? do
        assert_raise RuntimeError, ~r/EventWriter NATS credentials are required/, fn ->
          read_prod_config()
        end
      end
    end
  end

  test "prod boot refuses an explicitly enabled EventWriter without resolved NATS credentials" do
    with_env("EVENT_WRITER_ENABLED", "true")
    with_env("EVENT_WRITER_NATS_CREDS_FILE", nil)

    for {writer_url, core_creds} <- [
          {nil, nil},
          {nil, ""},
          {nil, " "},
          {"nats://events.example.internal:4224", "/run/serviceradar/creds/core.creds"}
        ] do
      with_env("EVENT_WRITER_NATS_URL", writer_url)
      with_env("NATS_CREDS_FILE", core_creds)

      assert_raise RuntimeError, ~r/EventWriter NATS credentials are required/, fn ->
        read_prod_config()
      end
    end
  end
end
