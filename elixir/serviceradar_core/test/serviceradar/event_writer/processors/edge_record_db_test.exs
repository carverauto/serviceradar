defmodule ServiceRadar.EventWriter.Processors.EdgeRecordDbTest do
  use ServiceRadar.DataCase, async: true

  alias Ash.Error.Unknown.UnknownError
  alias ServiceRadar.Actors.SystemActor
  alias Serviceradar.Agent.Addon.V1.TelemetryCounters
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DevicePubSub
  alias Serviceradar.Metric.V1.MetricBatch
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.Observability.ServiceStatusPubSub
  alias ServiceRadar.Repo
  alias ServiceRadar.StatusHandler
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepPubSub
  alias ServiceRadar.TestSupport.EdgeRecord.Batches
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Lease
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  require Ecto.Query

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 test hook" do
    test "sweep PubSub, service status PubSub, device invalidation, and mapper promotion wait for commit and drop on rollback" do
      %{
        record_bytes: record_bytes,
        headers: headers,
        record: record,
        batch: batch,
        slot: %{authenticated_agent_id: agent_id}
      } = Lease.build_frame(gateway_header: "gw-sweep-after-commit")

      actor = SystemActor.system(:edge_record_test)
      partition = Repo.get!(Partition, Ecto.UUID.cast!(record.network_scope_id))
      partition_slug = partition.slug
      execution_id = Ecto.UUID.cast!(batch.execution_id)

      mapper_job =
        MapperJob
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "mapper-#{System.unique_integer([:positive])}",
            partition: partition_slug,
            enabled: true,
            discovery_mode: :snmp,
            discovery_type: :full
          },
          actor: actor
        )
        |> Ash.create!()

      mapper_job_id = mapper_job.id
      test_pid = self()

      original_dispatcher =
        Application.fetch_env(:serviceradar_core, :sweep_mapper_promotion_dispatcher)

      on_exit(fn ->
        case original_dispatcher do
          {:ok, dispatcher} ->
            Application.put_env(
              :serviceradar_core,
              :sweep_mapper_promotion_dispatcher,
              dispatcher
            )

          :error ->
            Application.delete_env(:serviceradar_core, :sweep_mapper_promotion_dispatcher)
        end
      end)

      Application.put_env(:serviceradar_core, :sweep_mapper_promotion_dispatcher, fn job, opts ->
        send(
          test_pid,
          {:mapper_dispatched, job.id, Keyword.get(opts, :seeds), Repo.in_transaction?()}
        )

        {:ok, "cmd-after-commit"}
      end)

      assert :ok = SweepPubSub.subscribe_execution(execution_id)
      assert :ok = DevicePubSub.subscribe()

      assert :ok =
               Phoenix.PubSub.subscribe(ServiceRadar.PubSub, DevicePubSub.invalidation_topic())

      assert :ok = ServiceStatusPubSub.subscribe()

      rollback_hook = fn
        :before_commit, _event_id, _result ->
          assert Repo.in_transaction?()
          refute_received {:sweep_execution_started, %{execution_id: ^execution_id}}
          refute_received {:sweep_execution_progress, %{execution_id: ^execution_id}}
          refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}
          refute_received {:service_status_updated, %{agent_id: ^agent_id}}
          refute_received {:mapper_dispatched, ^mapper_job_id, _seeds, _in_tx?}
          refute_received {:device_updated, _uid, %{partition: ^partition_slug}}
          raise "injected rollback"

        _point, _event_id, _result ->
          :ok
      end

      assert_raise RuntimeError, "injected rollback", fn ->
        EdgeRecord.ingest(record_bytes, headers, Repo, test_hook: rollback_hook)
      end

      refute_received {:sweep_execution_started, %{execution_id: ^execution_id}}
      refute_received {:sweep_execution_progress, %{execution_id: ^execution_id}}
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}
      refute_received {:service_status_updated, %{agent_id: ^agent_id}}
      refute_received {:mapper_dispatched, ^mapper_job_id, _seeds, _in_tx?}
      refute_received {:device_updated, _uid, %{partition: ^partition_slug}}

      assert {:error, %UnknownError{}} =
               Ash.transact([SweepGroup], fn ->
                 assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
                 refute_received {:sweep_execution_started, %{execution_id: ^execution_id}}
                 refute_received {:sweep_execution_progress, %{execution_id: ^execution_id}}
                 refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}
                 refute_received {:service_status_updated, %{agent_id: ^agent_id}}
                 refute_received {:mapper_dispatched, ^mapper_job_id, _seeds, _in_tx?}
                 refute_received {:device_updated, _uid, %{partition: ^partition_slug}}
                 {:error, :outer_abort}
               end)

      refute_received {:sweep_execution_started, %{execution_id: ^execution_id}}
      refute_received {:sweep_execution_progress, %{execution_id: ^execution_id}}
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}
      refute_received {:service_status_updated, %{agent_id: ^agent_id}}
      refute_received {:mapper_dispatched, ^mapper_job_id, _seeds, _in_tx?}
      refute_received {:device_updated, _uid, %{partition: ^partition_slug}}

      commit_hook = fn
        :before_commit, _event_id, _result ->
          assert Repo.in_transaction?()
          refute_received {:sweep_execution_started, %{execution_id: ^execution_id}}
          refute_received {:sweep_execution_progress, %{execution_id: ^execution_id}}
          refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}
          refute_received {:service_status_updated, %{agent_id: ^agent_id}}
          refute_received {:mapper_dispatched, ^mapper_job_id, _seeds, _in_tx?}
          refute_received {:device_updated, _uid, %{partition: ^partition_slug}}

          pending_promotion =
            Repo.one!(
              Ecto.Query.from(d in Device,
                where: d.partition == ^partition_slug and d.ip == "192.0.2.1",
                select: d.metadata
              )
            )["sweep_mapper_promotion"]

          assert pending_promotion["last_status"] == "dispatched"
          assert is_binary(pending_promotion["cooldown_until"])
          refute Map.has_key?(pending_promotion, "command_id")
          :ok

        _point, _event_id, _result ->
          :ok
      end

      assert {:ok, :inserted} =
               EdgeRecord.ingest(record_bytes, headers, Repo, test_hook: commit_hook)

      device =
        Repo.one!(
          Ecto.Query.from(d in Device,
            where: d.partition == ^partition_slug and d.ip == "192.0.2.1"
          )
        )

      device_uid = device.uid

      assert_received {:sweep_execution_started, %{execution_id: ^execution_id}}
      refute_received {:sweep_execution_started, %{execution_id: ^execution_id}}

      assert_received {:sweep_execution_progress,
                       %{execution_id: ^execution_id, hosts_processed: 1}}

      assert_received {:sweep_execution_completed, %{execution_id: ^execution_id}}
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert_received {:service_status_updated,
                       %{agent_id: ^agent_id, service_name: "network_sweep"}}

      refute_received {:service_status_updated, %{agent_id: ^agent_id}}

      assert_received {:mapper_dispatched, ^mapper_job_id, ["192.0.2.1"], false}
      refute_received {:mapper_dispatched, ^mapper_job_id, _seeds, _in_tx?}

      assert_received {:device_updated, ^device_uid,
                       %{
                         partition: ^partition_slug,
                         metadata: %{"sweep_mapper_promotion" => pending_promotion}
                       }}

      refute Map.has_key?(pending_promotion, "command_id")

      assert_received {:device_updated, ^device_uid,
                       %{
                         partition: ^partition_slug,
                         metadata: %{
                           "sweep_mapper_promotion" => %{"command_id" => "cmd-after-commit"}
                         }
                       }}

      refute_received {:device_updated, ^device_uid, _device}

      assert_received {:devices_invalidated, [^device_uid]}

      assert device.metadata["sweep_mapper_promotion"]["command_id"] == "cmd-after-commit"
      assert is_binary(device.metadata["sweep_mapper_promotion"]["cooldown_until"])
    end
  end

  describe "ingest/4 of telemetry batch records" do
    setup do
      original = Application.get_env(:serviceradar_core, StatusHandler, [])
      test = self()

      Application.put_env(:serviceradar_core, StatusHandler,
        addon_telemetry_publisher: fn subject, payload ->
          send(test, {:telemetry_routed, subject, payload})
          :ok
        end
      )

      on_exit(fn ->
        if original == [] do
          Application.delete_env(:serviceradar_core, StatusHandler)
        else
          Application.put_env(:serviceradar_core, StatusHandler, original)
        end
      end)

      :ok
    end

    test "a fresh plugin batch publishes its metrics attested to the assignment and routes its OCSF record" do
      frame =
        Batches.build_telemetry_frame([
          Batches.metrics_telemetry_record(),
          %TelemetryRecord{
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
            payload: TelemetryFields.encode!(%{"class_uid" => 4003, "message" => "synthetic"})
          }
        ])

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert_received {:metrics_published, subject, body, request_opts}
      assert subject == "metrics.timeseries.dns.dns_rpz_hits_total"
      assert {"Nats-Msg-Id", msg_id} = List.keyfind(request_opts[:headers], "Nats-Msg-Id", 0)
      assert is_binary(msg_id)

      published = MetricBatch.decode(body)
      assert published.resource.agent_id == frame.agent_id
      assert published.resource.gateway_id == ""
      assert published.resource.service_name == "plugin-telemetry"
      assert published.ingest_identity.source == "wasm-plugin"
      assert published.ingest_identity.producer_id == "assignment-telemetry-1"
      assert published.ingest_identity.producer_kind == "plugin"

      assert_received {:telemetry_routed, "events.ocsf.collector.v1", routed}
      assert {:ok, %{"class_uid" => 4003}} = TelemetryFields.decode(routed)
      assert Ledger.ledger_count(frame.record) == 1

      assert {:ok, :replay} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
      refute_received {:telemetry_routed, _subject, _payload}
    end

    test "an add-on OCSF record routes to the pdns subject" do
      frame =
        Batches.build_telemetry_frame(
          [
            %TelemetryRecord{
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: TelemetryFields.encode!(%{"class_uid" => 4003, "message" => "synthetic"})
            }
          ],
          producer_type: "addon",
          producer_id: "powerdns"
        )

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert_received {:telemetry_routed, "pdns.ocsf", _routed}
      refute_received {:metrics_published, _subject, _body, _opts}
    end

    test "a metric record with another schema is dropped, not published" do
      frame = Batches.build_telemetry_frame([Batches.metrics_telemetry_record("guest.metric.v9")])

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(frame.record) == 1
    end

    test "a record whose grant was revoked is refused and routes nothing" do
      frame = Batches.build_telemetry_frame([Batches.metrics_telemetry_record()])

      assert {:ok, 1} = OutputGrants.revoke_agent(frame.agent_id, :identity_superseded)

      assert {:error, :output_grant_not_current} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
      refute_received {:telemetry_routed, _subject, _payload}
      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a discovery record stamped as a plugin is refused at decode" do
      frame =
        Batches.build_telemetry_frame([
          %TelemetryRecord{
            payload_kind: :TELEMETRY_PAYLOAD_KIND_DISCOVERY_V1,
            payload: ~s({"devices":[]})
          }
        ])

      assert {:error, :telemetry_batch_discovery_producer} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a failed OCSF publish leaves no ledger row and the redelivery commits" do
      frame =
        Batches.build_telemetry_frame(
          [
            %TelemetryRecord{
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: TelemetryFields.encode!(%{"class_uid" => 4003, "message" => "synthetic"})
            }
          ],
          counters: %TelemetryCounters{received: 1, emitted: 1}
        )

      handler = "telemetry-ocsf-spool-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :plugin_metrics, :spool],
        fn _event, measurements, metadata, _config ->
          send(parent, {:plugin_metrics_spool, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      Application.put_env(:serviceradar_core, StatusHandler,
        addon_telemetry_publisher: fn _subject, _payload -> {:error, :not_connected} end
      )

      assert_raise RuntimeError, ~r/telemetry_route_failed/, fn ->
        EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: Common.stored_ack())
      end

      refute_received {:telemetry_routed, _subject, _payload}
      refute_received {:plugin_metrics_spool, _measurements, _metadata}
      assert Ledger.ledger_count(frame.record) == 0

      test = self()

      Application.put_env(:serviceradar_core, StatusHandler,
        addon_telemetry_publisher: fn subject, payload ->
          send(test, {:telemetry_routed, subject, payload})
          :ok
        end
      )

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert_received {:telemetry_routed, "events.ocsf.collector.v1", _routed}
      assert_received {:plugin_metrics_spool, %{received: 1, emitted: 1}, _metadata}
      assert Ledger.ledger_count(frame.record) == 1
    end

    test "a failed metric publish counts no spool sample and keeps its message id" do
      frame =
        Batches.build_telemetry_frame(
          [Batches.metrics_telemetry_record()],
          counters: %TelemetryCounters{received: 4, emitted: 4}
        )

      handler = "telemetry-metric-spool-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :plugin_metrics, :spool],
        fn _event, measurements, metadata, _config ->
          send(parent, {:plugin_metrics_spool, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      failing = fn subject, body, request_opts ->
        send(parent, {:metrics_published, subject, body, request_opts})
        {:error, :not_connected}
      end

      assert_raise EdgeRecordTransientError, ~r/telemetry_metrics_publish_failed/, fn ->
        EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: failing)
      end

      assert_received {:metrics_published, _subject, _body, failed_opts}
      refute_received {:plugin_metrics_spool, _measurements, _metadata}
      assert Ledger.ledger_count(frame.record) == 0

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert_received {:metrics_published, _subject, _body, recovered_opts}
      assert_received {:plugin_metrics_spool, %{received: 4, emitted: 4}, _metadata}
      assert Ledger.ledger_count(frame.record) == 1

      assert {"Nats-Msg-Id", msg_id} = List.keyfind(failed_opts[:headers], "Nats-Msg-Id", 0)
      assert {"Nats-Msg-Id", ^msg_id} = List.keyfind(recovered_opts[:headers], "Nats-Msg-Id", 0)
    end

    test "a batch without a host producer stamp is refused at decode" do
      frame = Batches.build_telemetry_frame([Batches.metrics_telemetry_record()], stamp: false)

      assert {:error, :telemetry_batch_producer} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert Ledger.ledger_count(frame.record) == 0
    end
  end
end
