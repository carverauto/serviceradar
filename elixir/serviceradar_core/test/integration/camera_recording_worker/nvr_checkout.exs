defmodule ServiceRadar.Test.CameraRecording.NVRCheckout do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import ServiceRadar.Test.CameraRecording.NVRFixtures
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadar.Camera.RelaySessionManager
  alias ServiceRadar.Repo

  def assert_checkout_pool_shutdown(ctx) do
    repo = saturated_checkout_repo()
    capture = sealing_capture(ctx)
    queue_freeze_checkout(capture, repo)
    %{pid: pool} = Ecto.Adapter.lookup_meta(repo)
    stop_supervised!(:checkout_repo)

    assert {:ok,
            %{
              status: :sealed_local,
              catalog: {:unconfirmed, {:shutdown, {DBConnection.Holder, :checkout, [^pool, _]}}},
              release: :released
            }} =
             Task.await(capture.task)

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  def assert_queued_registration_cutoff(ctx) do
    repo = saturated_checkout_repo()
    ingest = owner(ctx, 8_000)
    # Registration cuts off at lease_deadline - teardown_ms() (~4 s); bound
    # strictly before the 8 s lease expiry (and well below the 15 s checkout
    # timeout) without flaking on 750 ms of CI scheduling jitter.
    latest = System.monotonic_time(:millisecond) + 7_500

    {:ok, _viewer} =
      IngestOwnership.acquire_consumer(ingest, :viewer, Ecto.UUID.generate(), 8_000,
        actor: ctx.actor
      )

    capture = sealing_capture(ctx, ingest)
    queue_freeze_checkout(capture, repo)

    assert {:ok, %{status: :sealed_local, catalog: {:unconfirmed, :timeout}, release: :released}} =
             Task.await(capture.task, max(1, latest - System.monotonic_time(:millisecond)))

    assert System.monotonic_time(:millisecond) <= latest
    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  def assert_receipt_during_blocked_release(ctx) do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000

    Repo.checkout(fn ->
      send(capture.nvr.peer, {:descriptor, 503, ~s({"error":"descriptor_unavailable"})})
      await_queued_checkout(Repo, :proxy)

      # release_clean_consumer/1 hits two sequential 2 s cleanup timeouts
      # (teardown_ms() = 4 s) against the held checkout; 10 s stays strictly
      # below DBConnection's 15 s checkout timeout while absorbing CI load.
      assert {:ok, %{status: :sealed_local, release: {:release_pending_lease_expiry, :timeout}}} =
               Task.await(capture.task, 10_000)
    end)

    assert recorder_claim(ctx).state == :active
  end

  def assert_capture_after_lease_expiry(ctx) do
    ingest = owner(ctx, 10_000)
    capture = sealing_capture(ctx, ingest)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    claim = recorder_claim(ctx)
    assert {:ok, renewed} = IngestOwnership.renew(ingest, 30_000, actor: ctx.actor)
    assert renewed.epoch == capture.block.ingest_epoch
    assert DateTime.after?(renewed.lease_expires_at, claim.lease_expires_at)
    trace = :trace.session_create(:recorder_close, self(), [])
    on_exit(fn -> :trace.session_destroy(trace) end)
    Code.ensure_loaded!(RelaySessionManager)
    :trace.function(trace, {RelaySessionManager, :request_close, 2}, true, [])
    :trace.process(trace, capture.worker, true, [:call, :set_on_spawn])

    assert {:ok, {:ok, receipt}} =
             Repo.transaction(fn ->
               assert %{num_rows: 1} =
                        Repo.query!(
                          "SELECT id FROM platform.camera_recorder_claims WHERE id = $1 FOR UPDATE",
                          [
                            Ecto.UUID.dump!(claim.id)
                          ]
                        )

               send(capture.nvr.peer, {:descriptor, 503, ~s({"error":"descriptor_unavailable"})})

               await_capture(
                 fn ->
                   sql =
                     "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid)))"

                   if Repo.query!(sql).rows == [[true]], do: {:ready, :locked}, else: :waiting
                 end,
                 System.monotonic_time(:millisecond) + 2_000
               )

               Task.await(capture.task, 10_000)
             end)

    assert receipt.status == :sealed_local
    assert {:unregistered, {:descriptor_status, 503, _}} = receipt.catalog
    assert {:release_pending_lease_expiry, reason} = receipt.release
    assert reason
    relay_id = ctx.relay.id

    assert_receive {:trace, _pid, :call,
                    {RelaySessionManager, :request_close, [^relay_id, _opts]}},
                   2_000

    assert recorder_claim(ctx).state == :active
    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []

    await_capture(
      fn ->
        {:ok, current} = Ash.load(recorder_claim(ctx), :database_now, actor: ctx.actor)

        if DateTime.after?(current.database_now, current.lease_expires_at),
          do: {:ready, :expired},
          else: :waiting
      end,
      System.monotonic_time(:millisecond) + 12_000
    )

    remaining = update_in(ctx.media.units, &Enum.drop(&1, length(capture.units)))
    next = registering_capture(sealing_capture(remaining, renewed), fn bytes -> {200, bytes} end)
    assert next.block.ingest_owner_id == capture.block.ingest_owner_id
    assert next.block.ingest_epoch == capture.block.ingest_epoch
    assert next.receipt.recorder_epoch > claim.recorder_epoch
    assert {:registered, _id} = next.receipt.catalog
    assert next.receipt.release == :released
  end

  defp saturated_checkout_repo do
    repo =
      start_supervised!(
        {Repo,
         name: nil,
         pool: DBConnection.ConnectionPool,
         pool_size: 1,
         queue_interval: 30_000,
         queue_target: 30_000},
        id: :checkout_repo
      )

    %{pid: pool} = Ecto.Adapter.lookup_meta(repo)
    parent = self()

    hold = fn _conn ->
      send(parent, :connection_held)
      Process.sleep(:infinity)
    end

    holder =
      start_supervised!({Task, fn -> DBConnection.run(pool, hold, timeout: :infinity) end})

    ref = Process.monitor(holder)

    # The pool's first connection takes as long as the shared database needs.
    receive do
      :connection_held ->
        Process.demonitor(ref, [:flush])

      {:DOWN, ^ref, :process, ^holder, reason} ->
        flunk("no connection to hold: #{inspect(reason)}")
    end

    repo
  end

  defp queue_freeze_checkout(capture, repo) do
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    hook = {__MODULE__, make_ref()}
    event = [:ash, Ash.Domain.Info.short_name(ServiceRadar.Camera), :read, :stop]
    worker = capture.worker

    :ok =
      :telemetry.attach(
        hook,
        event,
        fn
          _, _, %{resource: CameraRecordingPolicy, action: :by_camera_profile}, _ ->
            if self() == worker or worker in Process.get(:"$callers", []) do
              Repo.put_dynamic_repo(repo)
            end

          _, _, _, _ ->
            :ok
        end,
        nil
      )

    try do
      {_descriptor, bytes} = capture.descriptor
      send(capture.nvr.peer, {:descriptor, 200, bytes})
      await_queued_checkout(repo, :pool)
    after
      :telemetry.detach(hook)
    end
  end

  defp await_queued_checkout(repo, source) do
    %{pid: pool, opts: opts} = Ecto.Adapter.lookup_meta(repo)

    await_capture(
      fn ->
        metrics = DBConnection.get_connection_metrics(pool, opts)

        case Enum.filter(metrics, &match?(%{source: {^source, _}}, &1)) do
          [%{ready_conn_count: 0, checkout_queue_length: 1}] -> {:ready, :queued}
          _ -> :waiting
        end
      end,
      System.monotonic_time(:millisecond) + 3_000
    )
  end
end
