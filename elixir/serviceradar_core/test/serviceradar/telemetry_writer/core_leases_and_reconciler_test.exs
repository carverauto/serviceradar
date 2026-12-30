defmodule ServiceRadar.TelemetryWriter.CoreLeasesAndReconcilerTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Cluster.ClusterStatus
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler
  alias ServiceRadar.TelemetryWriter.OtlpLogSubjects
  alias ServiceRadar.TelemetryWriter.StateStreamReconciler

  test "shared source broker payload starts unlimited retries at the stream ack wait" do
    config = ConsumerReconciler.default_config()
    stream = Map.put(hd(config.streams), :consumer_ack_wait_ns, 8_000_000_000)
    opts = ConsumerReconciler.ensure_opts(config, stream)

    payload =
      ServiceRadar.NATS.JetstreamConsumer.consumer_payload(
        opts[:stream_name],
        opts[:consumer_name],
        opts[:filter_subject],
        opts
      )

    assert payload.config.max_deliver == -1
    assert payload.config.ack_wait == 8_000_000_000

    assert payload.config.backoff ==
             [8_000_000_000, 15_000_000_000, 30_000_000_000, 60_000_000_000, 300_000_000_000]
  end

  describe "StateStreamReconciler" do
    test "settings read errors leave configured streams and durables untouched" do
      request = fn _, _ -> flunk("unexpected JetStream request") end

      assert {:error, :repo_unavailable} =
               StateStreamReconciler.reconcile_settings(request, {:error, :repo_unavailable}, [])
    end

    test "passive replicas skip boot, periodic and manual topology requests" do
      refute ClusterStatus.coordinator?()

      pid =
        start_supervised!(
          {StateStreamReconciler,
           name: :passive_writer_reconciler,
           interval_ms: 0,
           initial_delay_ms: 0,
           connect_fun: fn -> flunk("passive replica connected") end}
        )

      send(pid, :reconcile)
      assert :ok = StateStreamReconciler.reconcile(pid)
    end

    test "ClusterStatus.coordinator?/0 recognizes standalone coordinator mode" do
      prev_enabled = Application.get_env(:serviceradar_core, :cluster_enabled)
      prev_coord = Application.get_env(:serviceradar_core, :cluster_coordinator)

      on_exit(fn ->
        if is_nil(prev_enabled),
          do: Application.delete_env(:serviceradar_core, :cluster_enabled),
          else: Application.put_env(:serviceradar_core, :cluster_enabled, prev_enabled)

        if is_nil(prev_coord),
          do: Application.delete_env(:serviceradar_core, :cluster_coordinator),
          else: Application.put_env(:serviceradar_core, :cluster_coordinator, prev_coord)
      end)

      Application.put_env(:serviceradar_core, :cluster_enabled, false)
      Application.put_env(:serviceradar_core, :cluster_coordinator, true)
      assert ClusterStatus.coordinator?()

      Application.put_env(:serviceradar_core, :cluster_enabled, true)
      refute ClusterStatus.coordinator?()
    end

    test "uses active profile, collapses ordered durables with legacy pruning, and updates max_bytes" do
      existing =
        Map.new(Config.load().streams, fn source ->
          {source.stream_name,
           %{"config" => %{"name" => source.stream_name, "subjects" => [source.subject]}}}
        end)

      legacy_durables = %{
        "STATE_V1.state-v1-trivy_report-b000" => %{
          "filter_subject" => "state.v1.trivy_report.b000"
        },
        "STATE_V1.state-v1-trivy_report-b127" => %{
          "filter_subject" => "state.v1.trivy_report.b127"
        },
        "SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b042" => %{
          "filter_subject" => "traps.snmp.v1.*.b042"
        },
        "events.serviceradar-event-writer-logs" => %{"filter_subject" => "logs.>"},
        "events.serviceradar-event-writer-logs-b016" => %{"filter_subject" => "logs.v1.b016.>"},
        "events.serviceradar-event-writer-logs-b127" => %{"filter_subject" => "logs.v1.b127.>"},
        "events.serviceradar-event-writer-falco-b007" => %{
          "filter_subject" => "falco.logs.v1.b007.>"
        },
        "events.serviceradar-event-writer-bmp-causal" => %{"filter_subject" => "bmp.events.>"},
        "events.serviceradar-event-writer-bmp-causal-b000" => %{
          "filter_subject" => "bmp.events.v1.b000.>"
        },
        "events.serviceradar-event-writer-bmp-causal-b127" => %{
          "filter_subject" => "bmp.events.v1.b127.>"
        },
        "metrics.serviceradar-event-writer-metrics" => %{"filter_subject" => "metrics.>"},
        "metrics.serviceradar-event-writer-metrics-b099" => %{
          "filter_subject" => "metrics.v1.b099.>"
        }
      }

      streams =
        start_supervised!(
          {Agent,
           fn ->
             %{streams: existing, durables: legacy_durables, updates: [], events: []}
           end}
        )

      request = fn subject, body ->
        case subject do
          "$JS.API.STREAM.INFO.events" when body != "" ->
            {:error, :subject_history_unavailable}

          "$JS.API.STREAM.INFO." <> name ->
            {:ok,
             Jason.encode!(
               Agent.get(streams, &Map.get(&1.streams, name)) || %{"error" => %{"code" => 404}}
             )}

          "$JS.API.STREAM.CREATE." <> name ->
            entry = %{"config" => Jason.decode!(body), "state" => %{"bytes" => 0}}
            Agent.update(streams, &put_in(&1, [:streams, name], entry))
            {:ok, Jason.encode!(entry)}

          "$JS.API.STREAM.UPDATE." <> name ->
            cfg = Jason.decode!(body)

            Agent.update(streams, fn st ->
              st |> put_in([:streams, name, "config"], cfg) |> update_in([:updates], &[name | &1])
            end)

            {:ok, Jason.encode!(%{"config" => cfg})}

          "$JS.API.STREAM.MSG.GET.KV_serviceradar_cutover" ->
            case Agent.get(streams, & &1[:cutover_value]) do
              nil -> {:ok, Jason.encode!(%{"error" => %{"code" => 404, "err_code" => 10_037}})}
              val -> {:ok, Jason.encode!(%{"message" => %{"data" => Base.encode64(val)}})}
            end

          "$KV.serviceradar_cutover.scale-alert-evaluation-pipeline" ->
            Agent.update(streams, &Map.put(&1, :cutover_value, body))
            {:ok, Jason.encode!(%{"stream" => "KV_serviceradar_cutover", "seq" => 1})}

          "$JS.API.CONSUMER.NAMES." <> stream ->
            prefix = stream <> "."

            names =
              streams
              |> Agent.get(fn st ->
                for {key, _} <- st.durables,
                    String.starts_with?(key, prefix),
                    do: String.replace_prefix(key, prefix, "")
              end)
              |> Enum.sort()

            {:ok, Jason.encode!(%{"consumers" => names, "total" => length(names), "offset" => 0})}

          "$JS.API.CONSUMER.DELETE." <> rest ->
            Agent.update(streams, fn st ->
              st
              |> update_in([:durables], &Map.delete(&1, rest))
              |> update_in([:events], &[{:delete, rest} | &1])
            end)

            {:ok, Jason.encode!(%{"success" => true})}

          "$JS.API.CONSUMER.INFO." <> rest ->
            case Agent.get(streams, & &1.durables[rest]) do
              nil -> {:ok, Jason.encode!(%{error: %{code: 404}})}
              cfg -> {:ok, Jason.encode!(%{config: cfg})}
            end

          "$JS.API.CONSUMER.DURABLE.CREATE." <> rest ->
            cfg = Jason.decode!(body)["config"]

            Agent.update(streams, fn st ->
              st
              |> put_in([:durables, rest], cfg)
              |> update_in([:events], &[{:create, rest} | &1])
            end)

            {:ok, Jason.encode!(%{"name" => cfg["durable_name"]})}
        end
      end

      for {key, value} <- [
            {"OTEL_LOGS_SUBJECT", "logs.deployed.custom.example"},
            {"AGENT_GATEWAY_OTLP_RELAY_LOGS_SUBJECT", "logs.custom.region.example"}
          ] do
        previous = System.get_env(key)
        System.put_env(key, value)

        on_exit(fn ->
          if previous, do: System.put_env(key, previous), else: System.delete_env(key)
        end)
      end

      query = fn _, [] ->
        {:ok,
         %{
           rows: [
             ["invalid.example", "otel.metrics.raw"],
             ["rum.beacons", nil],
             ["invalid.example", "events.analytics.inventory.lifecycle"],
             ["invalid.example", "events.v1.b017.flow.attribution"],
             ["invalid.example", "logs.*"],
             ["metrics.custom", nil],
             ["invalid.example", "metrics.custom"],
             ["events.otlp", "logs.collector.only.example"],
             ["edge.example", "collectorlogs"],
             ["events.custom", "logs.otel"],
             ["events.custom", "logs.v1.b127.example"],
             ["invalid.example", "logs.v1.b128.example"]
           ]
         }}
      end

      assert {:error, :offline} =
               OtlpLogSubjects.load(fn _, [] -> {:error, :offline} end)

      assert {:ok, subjects} = OtlpLogSubjects.load(query)

      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 otlp_subjects: subjects,
                 cutover_ready?: fn -> true end
               )

      snapshot =
        ServiceRadar.TelemetryWriter.Settings.defaults()
        |> ServiceRadar.TelemetryWriter.SnapshotPublisher.encode_settings_snapshot(subjects)
        |> Jason.decode!()

      assert snapshot["otlp_prefixes"] == ["events.otlp", "edge.example", "events.custom"]
      assert "collectorlogs" in snapshot["otlp_log_subjects"]
      assert "logs.v1.b127.example" in snapshot["otlp_log_subjects"]
      refute "logs.v1.b128.example" in snapshot["otlp_log_subjects"]
      refute "otel.metrics.raw" in snapshot["otlp_log_subjects"]
      refute "metrics.custom" in snapshot["otlp_log_subjects"]
      refute "logs.*" in snapshot["otlp_log_subjects"]
      refute "events.analytics.inventory.lifecycle" in snapshot["otlp_log_subjects"]
      refute "events.v1.b017.flow.attribution" in snapshot["otlp_log_subjects"]
      assert "logs.collector.only.example" in snapshot["otlp_log_subjects"]
      assert "logs.deployed.custom.example" in snapshot["otlp_log_subjects"]
      assert "logs.custom.region.example" in snapshot["otlp_log_subjects"]
      st = Agent.get(streams, & &1)
      events = Enum.reverse(st.events)

      # Verify WorkQueue migration deletes legacy -bNNN BEFORE creating single family consumer.
      del_trivy =
        Enum.find_index(events, &(&1 == {:delete, "STATE_V1.state-v1-trivy_report-b000"}))

      create_trivy = Enum.find_index(events, &(&1 == {:create, "STATE_V1.state-v1-trivy_report"}))
      assert is_integer(del_trivy) and is_integer(create_trivy) and del_trivy < create_trivy

      del_snmp =
        Enum.find_index(
          events,
          &(&1 == {:delete, "SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b042"})
        )

      create_snmp =
        Enum.find_index(
          events,
          &(&1 == {:create, "SNMP_TRAPS.serviceradar-event-writer-snmp-traps"})
        )

      assert is_integer(del_snmp) and is_integer(create_snmp) and del_snmp < create_snmp

      # Verify source-stream unsharded legacy durable is deleted AFTER shard b000 is created.
      create_logs0 =
        Enum.find_index(events, &(&1 == {:create, "events.serviceradar-event-writer-logs-b000"}))

      del_logs =
        Enum.find_index(events, &(&1 == {:delete, "events.serviceradar-event-writer-logs"}))

      assert is_integer(create_logs0) and is_integer(del_logs) and create_logs0 < del_logs

      create_arancini_updates =
        Enum.find_index(
          events,
          &(&1 == {:create, "ARANCINI_CAUSAL.serviceradar-event-writer-arancini-causal"})
        )

      create_arancini_peers =
        Enum.find_index(
          events,
          &(&1 == {:create, "ARANCINI_CAUSAL.serviceradar-event-writer-arancini-peers"})
        )

      for retired_bmp <- [
            "events.serviceradar-event-writer-bmp-causal",
            "events.serviceradar-event-writer-bmp-causal-b000",
            "events.serviceradar-event-writer-bmp-causal-b127"
          ] do
        del_idx = Enum.find_index(events, &(&1 == {:delete, retired_bmp}))

        assert is_integer(del_idx) and is_integer(create_arancini_updates) and
                 is_integer(create_arancini_peers) and
                 create_arancini_updates < del_idx and create_arancini_peers < del_idx

        refute {:create, retired_bmp} in events
      end

      for obsolete <- Map.keys(legacy_durables) do
        refute Map.has_key?(st.durables, obsolete),
               "expected obsolete consumer #{obsolete} deleted"
      end

      for key <- [
            "events.serviceradar-event-writer-logs-b000",
            "SNMP_TRAPS.serviceradar-event-writer-snmp-traps"
          ] do
        durable = Map.fetch!(st.durables, key)
        assert durable["max_deliver"] == -1
        assert durable["ack_wait"] == 15_000_000_000

        assert durable["backoff"] ==
                 [15_000_000_000, 15_000_000_000, 30_000_000_000, 60_000_000_000, 300_000_000_000]
      end

      health = st.streams["TELEMETRY_WRITER_HEALTH"]["config"]
      assert health["subjects"] == ["serviceradar.telemetry_writer.health.>"]
      assert health["max_bytes"] > 0 and health["max_age"] > 0
      assert health["max_msgs_per_subject"] == 1
      consumer = st.durables["TELEMETRY_WRITER_HEALTH.writer-health"]
      assert consumer["deliver_subject"] == "serviceradar.telemetry_writer.heartbeat_delivery"
      assert consumer["deliver_policy"] == "last_per_subject"
      assert consumer["ack_policy"] == "none"
      assert st.streams["STATE_V1"]["config"]["num_replicas"] == 1
      assert st.streams["TELEMETRY_DLQ_V1"]["config"]["num_replicas"] == 1

      assert st.streams["ALERT_CANDIDATES_V1_S0"]["config"]["subjects"] == [
               "alerts.candidates.v1.>"
             ]

      assert st.streams["ALERT_CANDIDATES_V1_S0"]["config"]["num_replicas"] == 1
      assert st.streams["SNMP_TRAPS"]["config"]["num_replicas"] == 1
      assert st.streams["KV_serviceradar_cutover"]["config"]["allow_direct"] == true
      assert st.cutover_value == "open"

      for bucket <- ~w(telemetry_block_leases SERVICERADAR_WRITER_LEASES) do
        config = st.streams["KV_#{bucket}"]["config"]
        assert config["subjects"] == ["$KV.#{bucket}.>"]
        assert config["max_msgs_per_subject"] == 1
        assert config["max_bytes"] == 4_194_304
        if bucket == "telemetry_block_leases", do: assert(config["max_age"] == 60_000_000_000)
      end

      refute Map.has_key?(st.streams, "KV_anomaly_scorer_leases")
      refute Map.has_key?(st.durables, "metrics.serviceradar-anomaly-scorer-gnmi-b000")

      # Sharded high-volume streams: 16 shards (b000..b015), 8 wire blocks each.
      for {stream, family, subject} <- [
            {"events", "logs", "logs.>"},
            {"events", "events", "events.>"},
            {"metrics", "metrics", "metrics.>"}
          ] do
        prefix = String.replace_suffix(subject, ".>", "")
        key = "#{stream}.serviceradar-event-writer-#{family}-b000"
        assert st.durables[key]["max_ack_pending"] == 1_024
        filters = st.durables[key]["filter_subjects"]
        assert length(filters) <= 64
        assert "#{prefix}.v1.b000.>" in filters
        assert "#{prefix}.v1.b007.>" in filters
        refute subject in filters

        for shard <- 1..15 do
          token = String.pad_leading(Integer.to_string(shard), 3, "0")
          durable = st.durables["#{stream}.serviceradar-event-writer-#{family}-b#{token}"]

          expected =
            for b <- (shard * 8)..(shard * 8 + 7),
                do: "#{prefix}.v1.b#{String.pad_leading(Integer.to_string(b), 3, "0")}.>"

          assert durable["filter_subjects"] == expected
        end

        refute Map.has_key?(st.durables, "#{stream}.serviceradar-event-writer-#{family}-b016")
      end

      # Single-leased low-volume ordered streams.
      for {stream, family, subject} <- [
            {"events", "siem-causal", "siem.events.>"},
            {"analytics_predictions", "analytics-inventory", "signals.analytics.inventory.>"},
            {"analytics_predictions", "analytics-predictions", "signals.analytics.predictions.>"},
            {"trivy_reports", "trivy", "trivy.report.>"},
            {"ARANCINI_CAUSAL", "arancini-causal", "arancini.updates.>"},
            {"ARANCINI_CAUSAL", "arancini-peers", "arancini.peers.>"}
          ] do
        durable = st.durables["#{stream}.serviceradar-event-writer-#{family}"]
        assert durable["max_ack_pending"] == 1_024
        assert durable["filter_subject"] == subject
        refute Map.has_key?(st.durables, "#{stream}.serviceradar-event-writer-#{family}-b000")
      end

      for {family, subject} <- [{"pdns-ocsf", "pdns.ocsf"}, {"falco", "falco.logs"}] do
        durable = st.durables["events.serviceradar-event-writer-#{family}"]
        assert durable["filter_subjects"] == [subject, "#{subject}.v1.>"]
        assert "#{subject}.v1.>" in st.streams["events"]["config"]["subjects"]
      end

      assert "collectorlogs" in st.streams["events"]["config"]["subjects"]

      for prefix <- ~w(events.otlp events.custom edge.example),
          suffix <- ~w(traces.raw metrics.raw metrics.derived) do
        subject = "#{prefix}.#{suffix}"

        if prefix == "edge.example",
          do: assert(subject in st.streams["events"]["config"]["subjects"])

        owners =
          for family <- ~w(events logs),
              filter <-
                st.durables["events.serviceradar-event-writer-#{family}-b000"]["filter_subjects"],
              matches?(String.split(filter, "."), String.split(subject, ".")),
              do: family

        assert owners == ["events"]
      end

      for {subject, expected} <- [
            {"collectorlogs", [0]},
            {"logs.collector.only.example", [0]},
            {"logs.deployed.custom.example", [0]},
            {"logs.custom.region.example", [0]},
            {"logs.v1.b000.example", [0]},
            {"logs.v1.b007.example", [0]},
            {"logs.v1.b008.example", [1]},
            {"logs.v1.b017.example", [2]},
            {"logs.v1.b127.example", [15]}
          ] do
        matches =
          for shard <- 0..15,
              token = String.pad_leading(Integer.to_string(shard), 3, "0"),
              config = st.durables["events.serviceradar-event-writer-logs-b#{token}"],
              filter <- config["filter_subjects"] || [config["filter_subject"]],
              matches?(String.split(filter, "."), String.split(subject, ".")),
              do: shard

        assert matches == expected
      end

      assert st.streams["SNMP_TRAPS"]["config"]["retention"] == "workqueue"

      assert st.durables["SNMP_TRAPS.serviceradar-event-writer-snmp-traps"]["filter_subject"] ==
               "traps.snmp.v1.>"

      logs_key = "events.serviceradar-event-writer-logs-b000"

      Agent.update(streams, fn state ->
        update_in(state, [:durables, logs_key, "filter_subjects"], &["otel.metrics.raw" | &1])
      end)

      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 otlp_subjects: %{logs: [], prefixes: []},
                 max_bytes: 512_000_000
               )

      assert Agent.get(streams, & &1.streams["STATE_V1"]["config"]["max_bytes"]) == 512_000_000
      assert "STATE_V1" in Agent.get(streams, & &1.updates)
      updated = Agent.get(streams, & &1.durables)

      assert "edge.example.metrics.raw" in updated["events.serviceradar-event-writer-events-b000"][
               "filter_subjects"
             ]

      refute "otel.metrics.raw" in updated[logs_key]["filter_subjects"]

      assert "collectorlogs" in updated["events.serviceradar-event-writer-logs-b000"][
               "filter_subjects"
             ]
    end

    test "provisions KV_anomaly_scorer_leases and 128 DeliverNew gNMI pull consumers when enabled" do
      existing =
        Map.new(Config.load().streams, fn source ->
          {source.stream_name,
           %{"config" => %{"name" => source.stream_name, "subjects" => [source.subject]}}}
        end)

      streams =
        start_supervised!(
          {Agent, fn -> %{streams: existing, durables: %{}} end},
          id: :anomaly_scorer_reconciler_agent
        )

      request = fn subject, body ->
        case subject do
          "$JS.API.STREAM.INFO." <> name ->
            {:ok,
             Jason.encode!(
               Agent.get(streams, &Map.get(&1.streams, name)) || %{"error" => %{"code" => 404}}
             )}

          "$JS.API.STREAM.CREATE." <> name ->
            entry = %{"config" => Jason.decode!(body), "state" => %{"bytes" => 0}}
            Agent.update(streams, &put_in(&1, [:streams, name], entry))
            {:ok, Jason.encode!(entry)}

          "$JS.API.STREAM.UPDATE." <> name ->
            cfg = Jason.decode!(body)
            Agent.update(streams, &put_in(&1, [:streams, name, "config"], cfg))
            {:ok, Jason.encode!(%{"config" => cfg})}

          "$JS.API.CONSUMER.NAMES." <> stream ->
            prefix = stream <> "."

            names =
              streams
              |> Agent.get(fn st ->
                for {key, _} <- st.durables,
                    String.starts_with?(key, prefix),
                    do: String.replace_prefix(key, prefix, "")
              end)
              |> Enum.sort()

            {:ok, Jason.encode!(%{"consumers" => names, "total" => length(names), "offset" => 0})}

          "$JS.API.CONSUMER.INFO." <> rest ->
            case Agent.get(streams, & &1.durables[rest]) do
              nil -> {:ok, Jason.encode!(%{error: %{code: 404}})}
              cfg -> {:ok, Jason.encode!(%{config: cfg})}
            end

          "$JS.API.CONSUMER.DURABLE.CREATE." <> rest ->
            cfg = Jason.decode!(body)["config"]
            Agent.update(streams, &put_in(&1, [:durables, rest], cfg))
            {:ok, Jason.encode!(%{"name" => cfg["durable_name"]})}

          "$JS.API.CONSUMER.DELETE." <> rest ->
            Agent.update(streams, &update_in(&1, [:durables], fn d -> Map.delete(d, rest) end))
            {:ok, Jason.encode!(%{"success" => true})}
        end
      end

      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 otlp_subjects: %{logs: [], prefixes: []},
                 cutover_ready?: fn -> false end,
                 anomaly_scorer_enabled: true
               )

      st = Agent.get(streams, & &1)

      lease_cfg = st.streams["KV_anomaly_scorer_leases"]["config"]
      assert lease_cfg["subjects"] == ["$KV.anomaly_scorer_leases.>"]
      assert lease_cfg["max_msgs_per_subject"] == 1
      assert lease_cfg["max_bytes"] == 4_194_304
      assert lease_cfg["allow_direct"] == true
      assert lease_cfg["num_replicas"] == 1
      refute Map.has_key?(lease_cfg, "max_age")

      for block <- 0..127 do
        token = String.pad_leading(Integer.to_string(block), 3, "0")
        durable = Map.fetch!(st.durables, "metrics.serviceradar-anomaly-scorer-gnmi-b#{token}")
        assert durable["durable_name"] == "serviceradar-anomaly-scorer-gnmi-b#{token}"
        assert durable["filter_subject"] == "metrics.v1.b#{token}.gnmi.>"
        assert durable["deliver_policy"] == "new"
        assert durable["ack_policy"] == "explicit"
        assert durable["max_deliver"] == -1
      end

      # Re-running reconciliation preserves all 128 scorer consumers (never pruned as legacy).
      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 otlp_subjects: %{logs: [], prefixes: []},
                 cutover_ready?: fn -> false end,
                 anomaly_scorer_enabled: true
               )

      st_after = Agent.get(streams, & &1)
      assert Map.has_key?(st_after.durables, "metrics.serviceradar-anomaly-scorer-gnmi-b000")
      assert Map.has_key?(st_after.durables, "metrics.serviceradar-anomaly-scorer-gnmi-b127")
    end
  end

  defp matches?([">"], [_ | _]), do: true

  defp matches?([head | rest], [token | tail]) when head == "*" or head == token,
    do: matches?(rest, tail)

  defp matches?([], []), do: true
  defp matches?(_, _), do: false
end
