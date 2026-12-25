defmodule ServiceRadarCoreElx.ProductionRuntimeConfigTest do
  # Guard against config drift between serviceradar_core and this release
  # wrapper: the deployed image only evaluates THIS tree's runtime.exs, so a
  # worker scheduled solely in serviceradar_core/config/runtime.exs never runs
  # in production. Evaluates the release runtime config the way a prod boot
  # would (required env stubbed) and asserts the Oban crontab is complete.
  use ExUnit.Case, async: false

  alias Oban.Plugins.Cron
  alias Oban.Plugins.Lifeline
  alias Oban.Pruner
  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Automation.Ansible.FileCallbackResponsePolicyProvider
  alias ServiceRadar.Edge.AgentCommandCleanupWorker
  alias ServiceRadar.EventWriter.Config, as: EventWriterConfig
  alias ServiceRadar.Jobs.RootSpanRatioWorker
  alias ServiceRadar.Jobs.SecurityEventsRetentionWorker
  alias ServiceRadar.Jobs.SettingsBackupDestination.ExportScheduler
  alias ServiceRadar.Jobs.TimeLimit
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.Observability.ApiEventsRetentionWorker
  alias ServiceRadar.Observability.CapacityForecasting.Worker
  alias ServiceRadar.Observability.StatefulAlertEngine.RecoveryWorker
  alias ServiceRadar.Security.AuditVersionRetentionWorker
  alias ServiceRadar.WebRTC.RelayMonitor
  alias ServiceRadarCoreElx.CameraRelay.MediaPorts
  alias ServiceRadarRecording.Storage

  @base_config Path.expand("../../config/config.exs", __DIR__)
  @prod_config Path.expand("../../config/prod.exs", __DIR__)
  @runtime_config Path.expand("../../config/runtime.exs", __DIR__)
  @core_base_config Path.expand("../../../serviceradar_core/config/config.exs", __DIR__)
  @core_dev_config Path.expand("../../../serviceradar_core/config/dev.exs", __DIR__)
  @core_runtime_config Path.expand("../../../serviceradar_core/config/runtime.exs", __DIR__)

  @required_production_workers [
    ServiceRadar.CompositeChecks.TickWorker,
    ServiceRadar.Edge.EdgeLedgerRetentionWorker,
    ServiceRadar.Edge.RemoteAccessRecordingReaperWorker,
    ServiceRadar.Edge.RemoteAccessSessionReaperWorker,
    ServiceRadar.Edge.RemoteAccessVersionRetentionWorker,
    ServiceRadar.Inventory.ExposureReconciliationWorker,
    ServiceRadar.Jobs.AlertsRetentionWorker,
    ServiceRadar.Jobs.PruneStaleAgentsWorker,
    RootSpanRatioWorker,
    SecurityEventsRetentionWorker,
    ApiEventsRetentionWorker,
    AuditVersionRetentionWorker,
    ServiceRadar.Jobs.RefreshLogsSeverityStatsWorker,
    ExportScheduler,
    ServiceRadar.EventWriter.LifecycleAdmissionDrainWorker,
    ServiceRadar.Observability.AnomalyAddonConfigProjector,
    ServiceRadar.Observability.AnomalyAlertLivenessWorker,
    ServiceRadar.Observability.AnomalyEpisodeStaleCloseWorker,
    ServiceRadar.Observability.AnomalyIngestSilenceWorker,
    Worker,
    ServiceRadar.Observability.DataRetentionWorker,
    ServiceRadar.Observability.PluginResultAttemptPruneWorker,
    ServiceRadar.Observability.ResolveStaleAnomaliesWorker,
    RecoveryWorker,
    ServiceRadar.Observability.SeasonalBaselineFreshnessWorker,
    ServiceRadar.Observability.SeasonalDisposition.EdgeBaselineProducer,
    ServiceRadar.Observability.SeasonalDisposition.Worker,
    ServiceRadar.SweepJobs.LeasePassWorker
  ]

  # The minimum env a prod evaluation requires; AshOban scheduler expansion is
  # skipped because it walks every Ash domain, while the workers under test are
  # scheduled through the explicit cron entries.
  @stub_env %{
    "CLOAK_KEY" => Base.encode64(:crypto.strong_rand_bytes(32)),
    "DATABASE_URL" => "ecto://user:pass@localhost/serviceradar_config_guard_test",
    "SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED" => "false"
  }

  setup do
    previous = Map.new(@stub_env, fn {name, _value} -> {name, System.get_env(name)} end)
    Enum.each(@stub_env, fn {name, value} -> System.put_env(name, value) end)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  test "prod Oban crontab schedules every required production worker" do
    oban_config = read_prod_config()[:serviceradar_core][Oban]
    assert Keyword.keyword?(oban_config)

    crontab =
      oban_config
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value([], fn
        {Cron, opts} -> Keyword.get(opts, :crontab, [])
        _other -> nil
      end)

    scheduled = Enum.map(crontab, &elem(&1, 1))

    for worker <- @required_production_workers do
      assert worker in scheduled, "missing production cron entry for #{inspect(worker)}"
    end
  end

  test "every worker with a cron entry in either config appears in the effective crontab of the core_elx release" do
    core_base_workers =
      @core_base_config
      |> Config.Reader.read!(env: :prod)
      |> oban_crontab()
      |> Enum.map(&elem(&1, 1))

    core_runtime_workers =
      @core_runtime_config
      |> Config.Reader.read!(env: :prod)
      |> oban_crontab()
      |> Enum.map(&elem(&1, 1))

    core_elx_crontab = oban_crontab(read_prod_config())
    core_elx_workers = Enum.map(core_elx_crontab, &elem(&1, 1))

    expected_workers = Enum.uniq(core_base_workers ++ core_runtime_workers ++ core_elx_workers)
    missing = expected_workers -- core_elx_workers

    assert missing == [],
           "workers scheduled in serviceradar_core config are missing from serviceradar_core_elx crontab: #{inspect(missing)}"
  end

  test "alert recovery is scheduled on its own queue, off maintenance" do
    oban = read_prod_config()[:serviceradar_core][Oban]
    queues = Keyword.fetch!(oban, :queues)

    assert queues[:alert_recovery] == 1
    assert is_integer(queues[:maintenance]) and queues[:maintenance] > 0

    entry =
      oban
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {Cron, opts} ->
          Enum.find(Keyword.get(opts, :crontab, []), fn
            {_expr, RecoveryWorker, _opts} -> true
            _other -> false
          end)

        _other ->
          nil
      end)

    assert {"* * * * *", RecoveryWorker, cron_opts} = entry
    assert cron_opts[:queue] == :alert_recovery
  end

  test "prod config uses the shipped Req client for Swoosh API adapters" do
    swoosh_config = Config.Reader.read!(@prod_config, env: :prod)[:swoosh]

    assert swoosh_config[:api_client] == Swoosh.ApiClient.Req
    assert Code.ensure_loaded?(Req)
    refute Code.ensure_loaded?(:hackney)
  end

  test "local mailer runtime retains the production Req API client" do
    with_env("SERVICERADAR_LOCAL_MAILER", "true")

    swoosh_config =
      @prod_config
      |> Config.Reader.read!(env: :prod)
      |> Config.Reader.merge(read_prod_config())
      |> Keyword.fetch!(:swoosh)

    assert swoosh_config[:api_client] == Swoosh.ApiClient.Req
    assert swoosh_config[:local] == true
  end

  # The deployed image evaluates only this tree's runtime.exs, so the Helm
  # mailer environment reaching serviceradar_core's runtime.exs proves nothing
  # about production. These three assert the whole chain: Helm sets
  # SMTP_RELAY_*, this runtime.exs turns it into a mailer, and an unconfigured
  # deployment is left in the state OutboundMail.diagnose/0 refuses rather than
  # one that reports every send as successful.
  test "prod config builds an SMTP mailer from the Helm relay environment" do
    with_env("SMTP_RELAY_HOST", "smtp.example.com")
    with_env("SMTP_RELAY_PORT", "2525")
    with_env("SMTP_RELAY_USERNAME", "serviceradar")
    with_env("SMTP_RELAY_PASSWORD", "relay-password")

    mailer = read_prod_config()[:serviceradar_core][ServiceRadar.Mailer]

    assert mailer[:adapter] == Swoosh.Adapters.SMTP
    assert mailer[:relay] == "smtp.example.com"
    assert mailer[:port] == 2525
    assert mailer[:username] == "serviceradar"
    assert :ok = ServiceRadar.OutboundMail.diagnose(mailer)
  end

  test "prod config leaves an unconfigured deployment in a state that fails validation" do
    with_env("SMTP_RELAY_HOST", nil)
    with_env("SERVICERADAR_MAILER_ADAPTER", nil)
    with_env("SERVICERADAR_LOCAL_MAILER", nil)

    mailer = read_prod_config()[:serviceradar_core][ServiceRadar.Mailer]

    assert mailer[:adapter] == Swoosh.Adapters.Test

    assert {:error, {:non_delivering_adapter, message}} =
             ServiceRadar.OutboundMail.diagnose(mailer)

    assert message =~ "Swoosh.Adapters.Test"
    assert message =~ "delivers nothing"
    assert message =~ "set Adapter to SMTP"
  end

  test "prod config selects the local mailbox when SERVICERADAR_LOCAL_MAILER is set" do
    with_env("SERVICERADAR_LOCAL_MAILER", "true")

    mailer = read_prod_config()[:serviceradar_core][ServiceRadar.Mailer]

    assert mailer[:adapter] == Swoosh.Adapters.Local
  end

  test "prod config carries the seasonal disposition worker options" do
    opts =
      read_prod_config()[:serviceradar_core][
        ServiceRadar.Observability.SeasonalDisposition.Worker
      ]

    assert opts[:enabled] == true
    assert opts[:emit_verdicts?] == true
    assert opts[:seasonal_n_sigma] == 3.0
    assert opts[:min_bucket_samples] == 4
    assert opts[:confirm_slots] == 2
  end

  test "prod config parses capacity forecasting source opt-ins from env" do
    with_env("SERVICERADAR_CAPACITY_FORECASTING_SOURCE_OPT_INS", " cpu_usage, interface_rate ,")

    opts =
      read_prod_config()[:serviceradar_core][Worker]

    assert opts[:default_source_opt_ins] == ["cpu_usage", "interface_rate"]
  end

  test "prod config defaults capacity forecasting source opt-ins to empty" do
    with_env("SERVICERADAR_CAPACITY_FORECASTING_SOURCE_OPT_INS", nil)

    opts =
      read_prod_config()[:serviceradar_core][Worker]

    assert opts[:default_source_opt_ins] == []
  end

  # Core mints the plugin download URLs embedded in agent configs. An agent that
  # cannot reach the operator-facing URL (an on-prem load balancer without
  # hairpin NAT) must be handed the agent-facing one instead.
  test "prod config mints agent plugin downloads from AGENT_PLUGIN_STORAGE_PUBLIC_URL" do
    with_env("PLUGIN_STORAGE_PUBLIC_URL", "https://serviceradar.example.com")
    with_env("AGENT_PLUGIN_STORAGE_PUBLIC_URL", " https://agent-gateway.example.internal:50053 ")

    plugin_storage = read_prod_config()[:serviceradar_core][:plugin_storage]

    assert plugin_storage[:public_url] == "https://agent-gateway.example.internal:50053"
  end

  test "prod config falls back to PLUGIN_STORAGE_PUBLIC_URL for agent plugin downloads" do
    with_env("PLUGIN_STORAGE_PUBLIC_URL", "https://serviceradar.example.com")
    with_env("AGENT_PLUGIN_STORAGE_PUBLIC_URL", "")

    plugin_storage = read_prod_config()[:serviceradar_core][:plugin_storage]

    assert plugin_storage[:public_url] == "https://serviceradar.example.com"
  end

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

  test "prod recording event retention defaults to 30 days and reads seconds or days" do
    retention = fn ->
      read_prod_config()[:serviceradar_core][ServiceRadar.Camera.RecordingEventRelay][
        :max_age_seconds
      ]
    end

    variable = "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE"

    for {value, seconds} <- [
          {nil, 2_592_000},
          {"  ", 2_592_000},
          {"45d", 3_888_000},
          {"7200", 7_200},
          {"9223372036", 9_223_372_036},
          {"106751d", 9_223_286_400}
        ] do
      with_env(variable, value)
      assert retention.() == seconds, "#{variable}=#{inspect(value)}"
    end

    # Malformed, shorter than the stream's two-minute duplicate window, or longer
    # than signed 64-bit nanoseconds hold, all of which JetStream refuses.
    for value <- ["60", "0d", "30days", "-1", "9223372037", "106752d"] do
      with_env(variable, value)
      error = catch_error(read_prod_config())
      assert Exception.message(error) =~ variable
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
    assert recovery.consumer_max_deliver == -1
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

  test "prod config exposes internal callback recovery without the bearer keyring" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "serviceradar-core-elx-callback-runtime-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    envelope_key = :crypto.strong_rand_bytes(32)
    keyring_path = Path.join(tmp_dir, "keyring.json")
    envelope_path = Path.join(tmp_dir, "envelope-key")

    File.write!(
      keyring_path,
      Jason.encode!(%{
        "active_key_id" => "callback-test",
        "keys" => %{"callback-test" => Base.encode64(:crypto.strong_rand_bytes(32))}
      })
    )

    File.write!(envelope_path, Base.encode64(envelope_key))
    File.chmod!(keyring_path, 0o600)
    File.chmod!(envelope_path, 0o600)

    with_env("SERVICERADAR_AUTOMATION_CALLBACK_HMAC_KEYRING_FILE", keyring_path)
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_FILE", envelope_path)
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_ID", "envelope-test")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ORIGIN", "https://callbacks.example.test")
    with_env("SERVICERADAR_AUTOMATION_CALLBACKS_ENABLED", "false")

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:automation_callback_grants] == []
    refute Keyword.has_key?(core_config, :automation_launch_envelope_key)
    refute Keyword.has_key?(core_config, :automation_launch_envelope_key_id)
    refute Keyword.has_key?(core_config, :automation_callback_origin)
  end

  test "prod config loads envelope custody and the non-secret continuation contract when enabled" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "serviceradar-core-elx-callback-policy-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    envelope_key = :crypto.strong_rand_bytes(32)
    envelope_path = Path.join(tmp_dir, "envelope-key")
    policy_path = Path.join(tmp_dir, "response-policy.json")
    File.write!(envelope_path, Base.encode64(envelope_key))
    File.write!(policy_path, Jason.encode!(response_policy_document()))
    File.chmod!(envelope_path, 0o600)
    File.chmod!(policy_path, 0o600)

    with_env("SERVICERADAR_AUTOMATION_CALLBACKS_ENABLED", "true")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_FILE", envelope_path)
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_ENVELOPE_KEY_ID", "envelope-test")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_AWX_CREDENTIAL_TYPE_ID", "68")
    with_env("SERVICERADAR_AUTOMATION_CALLBACK_AWX_ORGANIZATION_ID", "3")

    with_env(
      "SERVICERADAR_AUTOMATION_CALLBACK_AWX_INJECTOR_DIGEST",
      String.duplicate("a", 64)
    )

    with_env("SERVICERADAR_AUTOMATION_CALLBACK_RESPONSE_POLICY_FILE", policy_path)

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:automation_callback_grants] == []
    assert core_config[:automation_launch_envelope_key] == envelope_key
    assert core_config[:automation_launch_envelope_key_id] == "envelope-test"
    refute Keyword.has_key?(core_config, :automation_callback_origin)

    assert core_config[:automation_callback_awx_credential_contract] == [
             credential_type_id: 68,
             organization_id: 3,
             injector_digest: String.duplicate("a", 64)
           ]

    assert core_config[:automation_callback_response_policy_provider] ==
             FileCallbackResponsePolicyProvider

    assert core_config[FileCallbackResponsePolicyProvider] == [path: policy_path]
  end

  test "prod config bounds the WebRTC media ports only when a range is set" do
    with_env("SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE", nil)
    with_env("SERVICERADAR_WEBRTC_MEDIA_CIDRS", nil)
    assert read_prod_config()[:serviceradar_core_elx][MediaPorts] == [port_range: nil, cidrs: nil]

    with_env("SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE", "20000-20499")
    with_env("SERVICERADAR_WEBRTC_MEDIA_CIDRS", "192.0.2.0/24")

    assert read_prod_config()[:serviceradar_core_elx][MediaPorts] ==
             [port_range: "20000-20499", cidrs: "192.0.2.0/24"]
  end

  test "prod config names the single-hop TURN server only when one is set" do
    with_env("SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST", nil)
    assert read_prod_config()[:serviceradar_core_elx][:webrtc_single_hop_turn_host] == nil

    with_env("SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST", "turn.example.com")
    assert read_prod_config()[:serviceradar_core_elx][:webrtc_single_hop_turn_host] == "turn.example.com"
  end

  test "prod config monitors a TURN relay only when its status address is set" do
    with_env("SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS", nil)
    assert read_prod_config()[:serviceradar_core][RelayMonitor] == [target: nil]

    with_env("SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS", "relays.example.com:9478")

    assert read_prod_config()[:serviceradar_core][RelayMonitor] ==
             [target: %{host: "relays.example.com", port: 9478}]
  end

  # Module-scoped blocks are the drift this file was written to catch, but the
  # original guard only covered the Oban crontab. These four are defined in
  # elixir/serviceradar_core/config/runtime.exs; a release evaluates ONLY its own
  # runtime.exs, so each has to be mirrored in this tree or its env vars are
  # silently inert in production -- Application.get_env/3 falls through to the
  # compiled default and nothing logs. Confirmed 2026-08-27 by RPC against the
  # deployed demo node, where the TopologyGraph block read back nil.
  #
  # Blocks deliberately absent because nothing in this release reaches them:
  # RemoteAccessSSHCACommandSigner and ServiceRadar.Edge.RemoteAccessSSHCertificates.
  @mirrored_core_config_blocks [
    AgentCommandCleanupWorker,
    RootSpanRatioWorker,
    SecurityEventsRetentionWorker,
    ApiEventsRetentionWorker,
    AuditVersionRetentionWorker,
    TopologyGraph,
    ServiceRadar.Observability.ThreatIntelRawPayloadStore,
    ServiceRadar.WorkloadIdentity,
    ServiceRadar.Inventory.ExposureTransitionRelay,
    ServiceRadar.Inventory.ExposureDimensionRelay,
    StarRocks
  ]

  @topology_graph TopologyGraph

  test "prod config mirrors every serviceradar_core module block the release reads" do
    config = read_prod_config()[:serviceradar_core]

    for module <- @mirrored_core_config_blocks do
      assert Keyword.keyword?(config[module]),
             "config :serviceradar_core, #{inspect(module)} is missing from this release's " <>
               "runtime.exs, so its env vars are inert in production"
    end
  end

  # The list above is kept by hand, so a key nobody adds to it is not checked.
  # This compares the two files directly: every key core's runtime.exs sets
  # under :serviceradar_core must be set here too. Plain keys count as well as
  # module blocks. A key core sets only inside a branch the stubbed environment
  # does not take is not visible here; the list above covers those.

  # This release sets the key, but in a branch the stubbed environment skips.
  @set_conditionally_here [ServiceRadar.NATS.Connection]

  test "prod config sets every serviceradar_core key that core's runtime.exs sets" do
    core_keys =
      @core_runtime_config
      |> Config.Reader.read!(env: :prod)
      |> Keyword.get(:serviceradar_core, [])
      |> Keyword.keys()

    release_keys = Keyword.keys(read_prod_config()[:serviceradar_core])
    missing = core_keys -- (release_keys ++ @set_conditionally_here)

    assert core_keys != [],
           "core's runtime.exs set no :serviceradar_core keys; nothing was compared"

    assert missing == [],
           "set in serviceradar_core/config/runtime.exs but not in this release's " <>
             "runtime.exs, so their env vars are inert in production: #{inspect(missing)}"
  end

  test "prod config applies the Helm-rendered Ansible, add-on and prefix-tag settings" do
    with_env("ANSIBLE_CATALOG_BASE_DIR", "/var/lib/serviceradar/ansible_catalog")
    with_env("ANSIBLE_RETENTION_RUN_DETAIL_DAYS", "14")
    with_env("ANSIBLE_RETENTION_RUN_SUMMARY_DAYS", "")
    with_env("AWX_RUN_WATCHDOG_INTERVAL_SECONDS", "5")

    with_env(
      "SERVICERADAR_ENDPOINT_INVENTORY_ADDON_ARTIFACTS",
      ~s({"linux/amd64":"registry.example.com/addon@sha256:abc"})
    )

    with_env("SERVICERADAR_ENDPOINT_INVENTORY_ADDON_OCI_REF", "registry.example.com/addon:1.2.3")
    with_env("SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED", "true")
    with_env("SERVICERADAR_REMOTE_ACCESS_DESKTOP_RDP_ENABLED", "true")

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:ansible_catalog_base_dir] == "/var/lib/serviceradar/ansible_catalog"
    assert core_config[:ansible_retention_run_detail_days] == 14
    # Helm renders an empty string for "keep run summaries forever".
    assert core_config[:ansible_retention_run_summary_days] == nil
    # Below the 30-second floor the watchdog would hammer the controller.
    assert core_config[:awx_run_watchdog_interval_seconds] == 30
    assert core_config[:prefix_tag_enrichment_enabled] == true
    assert core_config[:remote_access_desktop_rdp_enabled] == true

    assert Enum.sort(core_config[:endpoint_inventory_native_addon_package]) == [
             artifacts: %{"linux/amd64" => "registry.example.com/addon@sha256:abc"},
             source_oci_ref: "registry.example.com/addon:1.2.3"
           ]

    # An add-on with nothing configured stays staged: no artifacts, no pins.
    assert core_config[:netprobe_native_addon_package] == [artifacts: %{}]
  end

  test "prod config computes no temp-directory default for the Ansible catalog" do
    # The migrations Job evaluates this file with a read-only root filesystem and
    # no /tmp, and does not set this variable. A default built from
    # System.tmp_dir!/0 here raised and failed every upgrade's migrations.
    with_env("ANSIBLE_CATALOG_BASE_DIR", nil)

    assert read_prod_config()[:serviceradar_core][:ansible_catalog_base_dir] == nil
  end

  test "prod config enables automated MTR by default" do
    core_config = read_prod_config()[:serviceradar_core]

    # Asserted here rather than in serviceradar_core because only this tree is
    # evaluated by the release; core's copy of these keys is inert in production.
    assert core_config[:mtr_automation_enabled] == true
    assert core_config[:mtr_automation_baseline_enabled] == true
    assert core_config[:mtr_automation_trigger_enabled] == true
    assert core_config[:mtr_automation_consensus_enabled] == true
  end

  test "prod config lets MTR_AUTOMATION_ENABLED seed the unset stage flags" do
    with_env("MTR_AUTOMATION_ENABLED", "false")

    core_config = read_prod_config()[:serviceradar_core]

    # `enabled` gates no worker itself -- it is the fallback each stage flag
    # inherits, which is why the chart renders all four.
    assert core_config[:mtr_automation_enabled] == false
    assert core_config[:mtr_automation_baseline_enabled] == false
    assert core_config[:mtr_automation_trigger_enabled] == false
    assert core_config[:mtr_automation_consensus_enabled] == false
  end

  test "prod config honours a per-stage MTR opt-out over the master value" do
    with_env("MTR_AUTOMATION_CONSENSUS_ENABLED", "false")

    core_config = read_prod_config()[:serviceradar_core]

    assert core_config[:mtr_automation_consensus_enabled] == false
    assert core_config[:mtr_automation_baseline_enabled] == true
    assert core_config[:mtr_automation_trigger_enabled] == true
  end

  test "prod config enables StarRocks from Helm env" do
    with_env("SERVICERADAR_STARROCKS_ENABLED", "true")
    with_env("SERVICERADAR_STARROCKS_CATALOG_ENABLED", "true")
    with_env("SERVICERADAR_STARROCKS_FE_HTTP", "http://lab-fe-service.starrocks.svc:8030")
    with_env("SERVICERADAR_STARROCKS_FE_HOST", "lab-fe-service.starrocks.svc")
    with_env("SERVICERADAR_STARROCKS_FE_QUERY_PORT", "9030")
    with_env("SERVICERADAR_STARROCKS_DATABASE", "serviceradar")

    starrocks =
      read_prod_config()[:serviceradar_core][StarRocks]

    assert starrocks[:enabled] == true
    assert starrocks[:catalog_enabled] == true

    assert starrocks[:fe_http] == "http://lab-fe-service.starrocks.svc:8030"
    assert starrocks[:fe_mysql_host] == "lab-fe-service.starrocks.svc"
    assert starrocks[:fe_mysql_port] == 9030
    assert starrocks[:database] == "serviceradar"
  end

  test "prod config wires the egress CONNECT proxy for external downloads" do
    with_env("SERVICERADAR_EGRESS_PROXY", "http://proxy.example.com:8080")

    assert read_prod_config()[:serviceradar_core][:egress_proxy] == %{
             scheme: :http,
             host: "proxy.example.com",
             port: 8080
           }
  end

  test "prod config leaves the egress proxy unset when the deployment has none" do
    with_env("SERVICERADAR_EGRESS_PROXY", nil)

    assert read_prod_config()[:serviceradar_core][:egress_proxy] == nil
  end

  test "canonical prune guard override is reachable from the environment" do
    refute read_prod_config()[:serviceradar_core][@topology_graph][:canonical_prune_guard_override]

    with_env("SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_GUARD_OVERRIDE", "true")

    assert read_prod_config()[:serviceradar_core][@topology_graph][:canonical_prune_guard_override]
  end

  test "canonical prune max fraction is reachable from the environment" do
    topology = read_prod_config()[:serviceradar_core][@topology_graph]
    assert topology[:canonical_prune_max_fraction] == 0.5

    with_env("SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_MAX_PERCENT", "80")

    assert read_prod_config()[:serviceradar_core][@topology_graph][:canonical_prune_max_fraction] ==
             0.8
  end

  test "agent command retention is reachable from the environment" do
    block = AgentCommandCleanupWorker
    assert read_prod_config()[:serviceradar_core][block][:retention_days] == 2

    with_env("AGENT_COMMAND_RETENTION_DAYS", "9")

    assert read_prod_config()[:serviceradar_core][block][:retention_days] == 9
  end

  # The chart sets these env vars on the core pod. Only this release's
  # runtime.exs is evaluated there.
  @audit_history_cron [
    {"23 3 * * *", SecurityEventsRetentionWorker, [queue: :maintenance]},
    {"51 3 * * *", ApiEventsRetentionWorker, [queue: :maintenance]},
    {"53 3 * * *", AuditVersionRetentionWorker, [queue: :maintenance]}
  ]

  @audit_version_defaults [
    ansible_playbook_run_days: 90,
    northbound_action_invocation_days: 90,
    northbound_action_event_handler_days: 90,
    network_credential_secret_days: 180,
    network_credential_rule_days: 180,
    proxmox_console_session_days: 180,
    ansible_controller_days: 180,
    ansible_playbook_days: 180,
    ansible_playbook_schedule_days: 180,
    ansible_playbook_repository_days: 180,
    northbound_action_provider_days: 180,
    northbound_action_descriptor_days: 180,
    visibility_profile_days: 180,
    auth_lockout_days: 180,
    authored_dashboard_days: 180,
    dashboard_report_schedule_days: 180,
    sweep_group_days: 180
  ]

  @audit_retention_env [
    "API_EVENTS_RETENTION_DAYS",
    "SECURITY_EVENTS_RETENTION_DAYS",
    "AUDIT_VERSION_RETENTION_BATCH_SIZE",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_RUN_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_INVOCATION_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_EVENT_HANDLER_DAYS",
    "AUDIT_RETENTION_NETWORK_CREDENTIAL_SECRET_DAYS",
    "AUDIT_RETENTION_NETWORK_CREDENTIAL_RULE_DAYS",
    "AUDIT_RETENTION_PROXMOX_CONSOLE_SESSION_DAYS",
    "AUDIT_RETENTION_ANSIBLE_CONTROLLER_DAYS",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_DAYS",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_SCHEDULE_DAYS",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_REPOSITORY_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_PROVIDER_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_DESCRIPTOR_DAYS",
    "AUDIT_RETENTION_VISIBILITY_PROFILE_DAYS",
    "AUDIT_RETENTION_AUTH_LOCKOUT_DAYS",
    "AUDIT_RETENTION_AUTHORED_DASHBOARD_DAYS",
    "AUDIT_RETENTION_DASHBOARD_REPORT_SCHEDULE_DAYS",
    "AUDIT_RETENTION_SWEEP_GROUP_DAYS"
  ]

  test "audit history retention is scheduled and reads its windows from the environment" do
    Enum.each(@audit_retention_env, &with_env(&1, nil))

    crontab = oban_crontab(read_prod_config())

    for entry <- @audit_history_cron do
      assert entry in crontab
      assert Enum.count(crontab, &(elem(&1, 1) == elem(entry, 1))) == 1
    end

    release = read_prod_config()[:serviceradar_core]
    assert release[ApiEventsRetentionWorker][:retention_days] == 90
    assert release[SecurityEventsRetentionWorker][:retention_days] == 90

    version = release[AuditVersionRetentionWorker]
    assert version[:batch_size] == 10_000

    for {key, days} <- @audit_version_defaults do
      assert version[key] == days
    end

    with_env("API_EVENTS_RETENTION_DAYS", "0")
    with_env("SECURITY_EVENTS_RETENTION_DAYS", "0")
    with_env("AUDIT_RETENTION_AUTH_LOCKOUT_DAYS", "0")
    with_env("AUDIT_RETENTION_ANSIBLE_PLAYBOOK_RUN_DAYS", "0")
    with_env("AUDIT_VERSION_RETENTION_BATCH_SIZE", "25")

    release = read_prod_config()[:serviceradar_core]
    assert release[ApiEventsRetentionWorker][:retention_days] == 1
    assert release[SecurityEventsRetentionWorker][:retention_days] == 1

    version = release[AuditVersionRetentionWorker]
    assert version[:auth_lockout_days] == 0
    assert version[:ansible_playbook_run_days] == 0
    assert version[:batch_size] == 25
    assert version[:sweep_group_days] == 180
  end

  # Helm renders SYNC_INGESTOR_* for core. Only serviceradar_core's runtime.exs
  # read them, so in this release they were inert and the queue ran on its
  # compiled defaults whatever the chart said.
  describe "sync ingestor settings" do
    @sync_ingestor_env ~w(
      SYNC_INGESTOR_ASYNC
      SYNC_INGESTOR_BATCH_CONCURRENCY
      SYNC_INGESTOR_COALESCE_MS
      SYNC_INGESTOR_MAX_INFLIGHT
      SYNC_INGESTOR_QUEUE_MAX_CHUNKS
      SYNC_INGESTOR_WORKER_TIMEOUT_MS
    )

    test "prod config applies the chart defaults when the environment is unset" do
      Enum.each(@sync_ingestor_env, &with_env(&1, nil))

      config = read_prod_config()[:serviceradar_core]

      assert config[:sync_ingestor_async] == true
      assert config[:sync_ingestor_batch_concurrency] == 2
      assert config[:sync_ingestor_coalesce_ms] == 250
      assert config[:sync_ingestor_max_inflight] == 2
      assert config[:sync_ingestor_queue_max_chunks] == 10
      assert config[:sync_ingestor_worker_timeout_ms] == 120_000
    end

    test "each setting is reachable from the environment" do
      with_env("SYNC_INGESTOR_ASYNC", "false")
      with_env("SYNC_INGESTOR_BATCH_CONCURRENCY", "4")
      with_env("SYNC_INGESTOR_COALESCE_MS", "500")
      with_env("SYNC_INGESTOR_MAX_INFLIGHT", "3")
      with_env("SYNC_INGESTOR_QUEUE_MAX_CHUNKS", "20")
      with_env("SYNC_INGESTOR_WORKER_TIMEOUT_MS", "900000")

      config = read_prod_config()[:serviceradar_core]

      assert config[:sync_ingestor_async] == false
      assert config[:sync_ingestor_batch_concurrency] == 4
      assert config[:sync_ingestor_coalesce_ms] == 500
      assert config[:sync_ingestor_max_inflight] == 3
      assert config[:sync_ingestor_queue_max_chunks] == 20
      assert config[:sync_ingestor_worker_timeout_ms] == 900_000
    end

    test "a worker timeout that is not a positive integer falls back to the default" do
      for value <- ["0", "-5", "abc", ""] do
        with_env("SYNC_INGESTOR_WORKER_TIMEOUT_MS", value)

        assert read_prod_config()[:serviceradar_core][:sync_ingestor_worker_timeout_ms] ==
                 120_000,
               "SYNC_INGESTOR_WORKER_TIMEOUT_MS=#{inspect(value)}"
      end
    end
  end

  describe "camera recording storage identity" do
    setup do
      for name <-
            ~w(SERVICERADAR_CAMERA_RECORDING_STORAGE_ID SERVICERADAR_CAMERA_RECORDING_IDENTITY_FILE SERVICERADAR_CAMERA_RECORDING_MEMBER SERVICERADAR_CAMERA_RECORDING_ENABLED SERVICERADAR_NVR_CLIENT_CONFIG_FILE SERVICERADAR_NVR_CLIENT_TOKEN_FILE) do
        with_env(name, nil)
      end

      :ok
    end

    test "preserves disabled defaults and scalar compatibility" do
      config = read_prod_config()[:serviceradar_core_elx]
      assert config[:camera_recording_storage_id] == nil
      assert config[:camera_recording_enabled] == false
      assert config[:camera_nvr_client_config_file] == nil
      assert config[:camera_nvr_client_token_file] == nil

      scalar = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
      with_env("SERVICERADAR_CAMERA_RECORDING_STORAGE_ID", scalar)
      assert read_prod_config()[:serviceradar_core_elx][:camera_recording_storage_id] == scalar
    end

    test "requires paired absolute paths for NVR client configuration" do
      with_env("SERVICERADAR_NVR_CLIENT_CONFIG_FILE", "/run/serviceradar/nvr-client/config.json")
      with_env("SERVICERADAR_NVR_CLIENT_TOKEN_FILE", "/run/serviceradar/nvr-client/token")
      config = read_prod_config()[:serviceradar_core_elx]
      assert config[:camera_nvr_client_config_file] == "/run/serviceradar/nvr-client/config.json"
      assert config[:camera_nvr_client_token_file] == "/run/serviceradar/nvr-client/token"

      for {cfg, tok, expected} <- [
            {"/run/serviceradar/nvr-client/config.json", nil, "must be configured together"},
            {nil, "/run/serviceradar/nvr-client/token", "must be configured together"},
            {"relative/config.json", "/run/serviceradar/nvr-client/token", "must be absolute paths"},
            {"/run/serviceradar/nvr-client/config.json", "relative/token", "must be absolute paths"}
          ] do
        with_env("SERVICERADAR_NVR_CLIENT_CONFIG_FILE", cfg)
        with_env("SERVICERADAR_NVR_CLIENT_TOKEN_FILE", tok)
        error = catch_error(read_prod_config())
        assert Exception.message(error) =~ expected
      end
    end

    test "selects the installed member without adopting or initializing a volume" do
      root = Path.join(System.tmp_dir!(), "recording-runtime-#{System.unique_integer([:positive, :monotonic])}")
      File.mkdir!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      spool = Path.join(root, "spool")
      File.mkdir!(spool)
      File.chmod!(spool, 0o700)
      path = Path.join(root, "identities.json")
      first = "00000000-0000-4000-8000-000000000011"
      second = "00000000-0000-4000-8000-000000000012"

      File.write!(
        path,
        Jason.encode!(%{"version" => 1, "members" => %{"camera-core-0" => first, "camera-core-1" => second}})
      )

      with_env("SERVICERADAR_CAMERA_RECORDING_IDENTITY_FILE", path)
      with_env("SERVICERADAR_CAMERA_RECORDING_MEMBER", "camera-core-1")
      with_env("SERVICERADAR_CAMERA_RECORDING_SPOOL_ROOT", spool)

      config = read_prod_config()[:serviceradar_core_elx]
      assert config[:camera_recording_storage_id] == second
      assert config[:camera_recording_enabled] == false
      assert File.ls!(spool) == []

      assert {:error, :storage_identity_missing} =
               Storage.open(spool, config[:camera_recording_storage_id])

      # The independently provisioned volume belongs to the other member.
      assert {:ok, _} = Storage.initialize(spool, first)
      marker = File.read!(Path.join(spool, ".storage-id"))

      assert {:error, :storage_identity_mismatch} =
               Storage.open(spool, config[:camera_recording_storage_id])

      assert File.read!(Path.join(spool, ".storage-id")) == marker

      with_env("SERVICERADAR_CAMERA_RECORDING_MEMBER", "camera-core-0")
      matching = read_prod_config()[:serviceradar_core_elx][:camera_recording_storage_id]
      assert matching == first
      assert {:ok, _} = Storage.open(spool, matching)

      with_env("SERVICERADAR_CAMERA_RECORDING_STORAGE_ID", first)
      error = catch_error(read_prod_config())
      assert Exception.message(error) =~ "conflicting_identity_sources"
      assert File.read!(Path.join(spool, ".storage-id")) == marker
    end
  end

  defp read_prod_event_writer_streams do
    with_env("EVENT_WRITER_ENABLED", "true")
    with_env("NATS_CREDS_FILE", "/run/serviceradar/creds/core.creds")

    read_prod_config()[:serviceradar_core][ServiceRadar.EventWriter][:streams] || []
  end

  defp with_env(name, value) do
    previous = System.get_env(name)

    case value do
      nil -> System.delete_env(name)
      _ -> System.put_env(name, value)
    end

    on_exit(fn ->
      case previous do
        nil -> System.delete_env(name)
        _ -> System.put_env(name, previous)
      end
    end)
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
      assert ServiceRadar.EventWriter.Supervisor.enabled?() == enabled?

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

  defp read_prod_config do
    Config.Reader.read!(@runtime_config, env: :prod)
  end

  defp oban_crontab(config) do
    config[:serviceradar_core][Oban]
    |> Keyword.fetch!(:plugins)
    |> Enum.find_value([], fn
      {Cron, opts} -> Keyword.get(opts, :crontab, [])
      _other -> nil
    end)
  end

  defp response_policy_document do
    %{
      "schema" => "serviceradar.automation.callback_response_policy/v1",
      "policies" => [
        %{
          "enabled" => true,
          "action" => "remote_access.ssh_ca.bundle.read",
          "action_version" => "1.0.0",
          "policy_version" => "ssh-policy-v1",
          "scope" => %{
            "tenant_id" => "platform",
            "controller_id" => "controller-farm01",
            "inventory_id" => 34,
            "job_template_id" => 42,
            "binding_id" => "binding-7",
            "binding_version" => 7,
            "approval_id" => "approval-8",
            "scm_revision" => String.duplicate("b", 40),
            "content_sha256" => String.duplicate("c", 64)
          },
          "review" => %{
            "state" => "approved",
            "reviewed_by_principal_type" => "human",
            "reviewed_by_principal_id" => "reviewer-1",
            "reviewed_at" => "2026-07-13T01:00:00.000000Z",
            "expires_at" => "2026-07-13T03:00:00.000000Z"
          },
          "signer_key_id" => "ca-main",
          "ca_keys" => [ca_key()],
          "targets" => [
            %{
              "state" => "ready",
              "target_identity" => %{
                "controller_id" => "controller-farm01",
                "inventory_id" => 34,
                "awx_host_id" => 100,
                "canonical_device_uid" => "device:linux-01"
              },
              "ca_key_ids" => ["ca-main"],
              "accounts" => [
                %{
                  "name" => "mfreeman",
                  "principals" => ["srp_v1_0123456789abcdefghijklmnop"]
                }
              ],
              "transaction" => %{}
            }
          ]
        }
      ]
    }
  end

  defp ca_key do
    type = "ssh-ed25519"
    key_bytes = :binary.copy(<<7>>, 32)
    blob = <<byte_size(type)::32, type::binary, byte_size(key_bytes)::32, key_bytes::binary>>

    %{
      "id" => "ca-main",
      "public_key" => type <> " " <> Base.encode64(blob),
      "fingerprint" => "SHA256:" <> Base.encode64(:crypto.hash(:sha256, blob), padding: false)
    }
  end

  test "base config includes NetworkConfig and NetworkChanges in ash_domains" do
    config = Config.Reader.read!(@base_config, env: :prod)
    domains = config[:serviceradar_core][:ash_domains] || []
    assert ServiceRadar.NetworkConfig in domains
    assert ServiceRadar.NetworkChanges in domains
  end

  test "prod Oban configures the dedicated nvr_archive queue with env override" do
    with_env("OBAN_QUEUE_NVR_ARCHIVE", nil)
    queues = read_prod_config()[:serviceradar_core][Oban][:queues]
    assert queues[:nvr_archive] == 2

    with_env("OBAN_QUEUE_NVR_ARCHIVE", "4")
    queues_override = read_prod_config()[:serviceradar_core][Oban][:queues]
    assert queues_override[:nvr_archive] == 4
  end

  # It goes by age alone: below the longest time limit it would start a second run of
  # a job that still runs.
  test "prod Oban rescues by age only what no time limit allows, whatever is configured" do
    with_env("OBAN_LIFELINE_RESCUE_AFTER_MS", "60000")
    plugins = read_prod_config()[:serviceradar_core][Oban][:plugins]

    assert {Lifeline, opts} = List.keyfind(plugins, Lifeline, 0)
    assert opts[:rescue_after] > TimeLimit.longest()
  end

  test "prod Oban crontab schedules the NVR member jobs on maintenance" do
    crontab = oban_crontab(read_prod_config())
    assert {"* * * * *", ServiceRadarCoreElx.CameraRecording.LocalRetentionJob, [queue: :maintenance]} in crontab
    assert {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.NVRReconcileJob, [queue: :maintenance]} in crontab
  end

  test "prod Oban crontab schedules object retention, the archive space warnings and the recount" do
    crontab = oban_crontab(read_prod_config())

    for {schedule, worker, queue} <- [
          {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJob, :nvr_archive},
          {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveCapacityAlertsJob, :maintenance},
          {"27 2 * * *", ServiceRadarCoreElx.CameraRecording.ArchiveTotalsRecountJob, :maintenance}
        ] do
      assert {schedule, worker, [queue: queue]} in crontab
    end
  end

  test "prod Oban crontab deduplicates SettingsBackupDestination.ExportScheduler when AshOban is enabled" do
    prev_domains = Application.get_env(:serviceradar_core, :ash_domains)
    Application.put_env(:serviceradar_core, :ash_domains, [ServiceRadar.Jobs])

    on_exit(fn ->
      case prev_domains do
        nil -> Application.delete_env(:serviceradar_core, :ash_domains)
        domains -> Application.put_env(:serviceradar_core, :ash_domains, domains)
      end
    end)

    worker = ExportScheduler

    for scheduler_enabled <- ["false", "true"] do
      with_env("SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED", scheduler_enabled)

      crontab = oban_crontab(read_prod_config())
      matches = Enum.filter(crontab, &(elem(&1, 1) == worker))

      assert [{"* * * * *", ^worker, opts}] = matches
      assert Keyword.get(opts, :queue) == :maintenance
      assert Keyword.get(opts, :priority) == 0

      job = worker.new(%{}, opts)
      assert job.valid?
      assert Ecto.Changeset.get_field(job, :priority) == 0
      assert Ecto.Changeset.get_field(job, :queue) == "maintenance"
    end
  end

  test "both core and core_elx runtime configs parse hub certificate-authorization and leaf listener flags" do
    for {auth_env, leaf_env, expected_auth, expected_leaf} <- [
          {nil, nil, false, false},
          {"false", "false", false, false},
          {"1", "yes", false, false},
          {"true", "false", true, false},
          {"false", "true", false, true},
          {"true", "true", true, true}
        ] do
      with_env("SERVICERADAR_NATS_CERTIFICATE_AUTHORIZATION_ENABLED", auth_env)
      with_env("SERVICERADAR_NATS_LEAF_LISTENER_ENABLED", leaf_env)

      for path <- [@core_runtime_config, @runtime_config] do
        serviceradar_cfg = Config.Reader.read!(path, env: :prod)[:serviceradar]

        assert serviceradar_cfg[:nats_certificate_authorization_enabled] == expected_auth,
               "expected nats_certificate_authorization_enabled=#{expected_auth} in #{path} for #{inspect(auth_env)}"

        assert serviceradar_cfg[:nats_leaf_listener_enabled] == expected_leaf,
               "expected nats_leaf_listener_enabled=#{expected_leaf} in #{path} for #{inspect(leaf_env)}"
      end
    end
  end

  test "core and core_elx Oban configs retain finished jobs for 7 days via Pruner" do
    configs = [
      {@runtime_config, :prod},
      {@core_base_config, :prod},
      {@core_base_config, :dev},
      {@core_dev_config, :dev},
      {@core_runtime_config, :prod}
    ]

    for {path, env} <- configs do
      oban_opts = Config.Reader.read!(path, env: env)[:serviceradar_core][Oban]
      conf = Oban.Config.new(oban_opts)

      assert {Pruner, pruner_opts} = List.keyfind(conf.plugins, Pruner, 0),
             "expected Oban.Pruner in #{path} (env: #{env})"

      assert pruner_opts[:max_age] == 604_800,
             "expected Oban.Pruner max_age == 604_800 in #{path} (env: #{env}), got: #{inspect(pruner_opts)}"
    end
  end
end
