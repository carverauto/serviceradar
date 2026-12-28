defmodule ServiceRadar.EventWriter.Processors.EdgeRecordCommittedFramesDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Observability.ServiceStatusPubSub
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepPubSub
  alias ServiceRadar.TestSupport.EdgeRecord.SweepFrame
  alias ServiceRadar.TestSupport.EdgeRecord.TraceFrame

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 test hook" do
    test "scheduled MTR and unleased sweep side effects wait for commit and drop on rollback" do
      mtr_frame = TraceFrame.build_scheduled_mtr_frame(gateway_header: "gw-mtr-after-commit")
      mtr_agent_id = mtr_frame.agent_id

      unleased_frame = SweepFrame.build_unleased_sweep_frame(gateway?: true)
      unleased_agent_id = unleased_frame.agent_id
      unleased_execution_id = unleased_frame.execution_id
      unleased_partition_slug = unleased_frame.partition_slug

      actor = SystemActor.system(:edge_record_test)

      existing_device =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: "device-existing-#{System.unique_integer([:positive])}",
            ip: "192.0.2.10",
            partition: unleased_partition_slug,
            hostname: "existing.example.com",
            is_available: false
          },
          actor: actor
        )
        |> Ash.create!()

      existing_device_uid = existing_device.uid

      assert :ok = ServiceStatusPubSub.subscribe()
      assert :ok = SweepPubSub.subscribe_execution(unleased_execution_id)

      assert :ok =
               Phoenix.PubSub.subscribe(ServiceRadar.PubSub, DevicePubSub.invalidation_topic())

      mtr_rollback_hook = fn
        :before_commit, _event_id, _result ->
          refute_received {:service_status_updated, %{agent_id: ^mtr_agent_id}}
          raise "injected mtr rollback"

        _point, _event_id, _result ->
          :ok
      end

      assert_raise RuntimeError, "injected mtr rollback", fn ->
        EdgeRecord.ingest(mtr_frame.record_bytes, mtr_frame.headers, Repo,
          test_hook: mtr_rollback_hook
        )
      end

      refute_received {:service_status_updated, %{agent_id: ^mtr_agent_id}}

      mtr_commit_hook = fn
        :before_commit, _event_id, _result ->
          refute_received {:service_status_updated, %{agent_id: ^mtr_agent_id}}
          :ok

        _point, _event_id, _result ->
          :ok
      end

      assert {:ok, :inserted} =
               EdgeRecord.ingest(mtr_frame.record_bytes, mtr_frame.headers, Repo,
                 test_hook: mtr_commit_hook
               )

      assert_received {:service_status_updated,
                       %{agent_id: ^mtr_agent_id, service_name: "mtr_traces"}}

      refute_received {:service_status_updated, %{agent_id: ^mtr_agent_id}}

      unleased_rollback_hook = fn
        :before_commit, _event_id, _result ->
          refute_received {:sweep_execution_started, %{execution_id: ^unleased_execution_id}}
          refute_received {:sweep_execution_progress, %{execution_id: ^unleased_execution_id}}
          refute_received {:sweep_execution_completed, %{execution_id: ^unleased_execution_id}}
          refute_received {:devices_invalidated, [^existing_device_uid]}
          refute_received {:service_status_updated, %{agent_id: ^unleased_agent_id}}
          raise "injected unleased rollback"

        _point, _event_id, _result ->
          :ok
      end

      assert_raise RuntimeError, "injected unleased rollback", fn ->
        EdgeRecord.ingest(unleased_frame.record_bytes, unleased_frame.headers, Repo,
          test_hook: unleased_rollback_hook
        )
      end

      refute_received {:sweep_execution_started, %{execution_id: ^unleased_execution_id}}
      refute_received {:sweep_execution_progress, %{execution_id: ^unleased_execution_id}}
      refute_received {:sweep_execution_completed, %{execution_id: ^unleased_execution_id}}
      refute_received {:devices_invalidated, [^existing_device_uid]}
      refute_received {:service_status_updated, %{agent_id: ^unleased_agent_id}}

      unleased_commit_hook = fn
        :before_commit, _event_id, _result ->
          refute_received {:sweep_execution_started, %{execution_id: ^unleased_execution_id}}
          refute_received {:sweep_execution_progress, %{execution_id: ^unleased_execution_id}}
          refute_received {:sweep_execution_completed, %{execution_id: ^unleased_execution_id}}
          refute_received {:devices_invalidated, [^existing_device_uid]}
          refute_received {:service_status_updated, %{agent_id: ^unleased_agent_id}}
          :ok

        _point, _event_id, _result ->
          :ok
      end

      assert {:ok, :inserted} =
               EdgeRecord.ingest(unleased_frame.record_bytes, unleased_frame.headers, Repo,
                 test_hook: unleased_commit_hook
               )

      assert_received {:sweep_execution_started, %{execution_id: ^unleased_execution_id}}
      refute_received {:sweep_execution_started, %{execution_id: ^unleased_execution_id}}

      assert_received {:sweep_execution_progress, %{execution_id: ^unleased_execution_id}}
      refute_received {:sweep_execution_progress, %{execution_id: ^unleased_execution_id}}

      assert_received {:sweep_execution_completed, %{execution_id: ^unleased_execution_id}}
      refute_received {:sweep_execution_completed, %{execution_id: ^unleased_execution_id}}

      # Two committed writes touch the existing device, and each announces it once: the
      # availability update, and the mapper-promotion state recording its skipped
      # promotion (the fixture partition has no eligible mapper job).
      assert_received {:devices_invalidated, [^existing_device_uid]}
      assert_received {:devices_invalidated, [^existing_device_uid]}
      refute_received {:devices_invalidated, [^existing_device_uid]}

      assert_received {:service_status_updated,
                       %{agent_id: ^unleased_agent_id, service_name: "network_sweep"}}

      refute_received {:service_status_updated, %{agent_id: ^unleased_agent_id}}
    end
  end
end
