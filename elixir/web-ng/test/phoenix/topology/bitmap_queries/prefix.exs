defmodule ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Prefix do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Phoenix.ChannelTest
  import ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Fixtures

  alias ServiceRadar.Identity.User
  alias ServiceRadar.PrefixTags.Loader
  alias ServiceRadar.PrefixTags.Native, as: PrefixNative
  alias ServiceRadar.PrefixTags.Registry
  alias ServiceRadar.PrefixTags.Store
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Topology.BitmapIndex
  alias ServiceRadarWebNG.Topology.BitmapPrefixTags
  alias ServiceRadarWebNG.Topology.BitmapQueries
  alias ServiceRadarWebNG.Topology.BitmapQueryAdmission
  alias ServiceRadarWebNG.Topology.BitmapQueryTasks
  alias ServiceRadarWebNG.Topology.Native
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.TileWatchTasks
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNGWeb.Endpoint
  alias ServiceRadarWebNGWeb.TopologyTileChannel
  alias ServiceRadarWebNGWeb.UserSocket

  @endpoint Endpoint
  @version version()
  @actor actor()

  def assert_refresh(cohort) do
    source = "synthetic-bitmap-" <> String.replace(Ecto.UUID.generate(), "-", "")
    on_exit(fn -> Store.clear(source) end)
    # The owner discovers sources through the registry; reuse an application-owned one.
    if !Process.whereis(Registry), do: start_supervised!(Registry)

    included =
      create("sr:bitmap-fence-#{System.unique_integer([:positive])}", %{
        region: cohort,
        is_available: true,
        ip: "192.0.2.10"
      })

    user =
      User
      |> Ash.Changeset.for_create(
        :create,
        %{email: "bitmap-fence-#{System.unique_integer([:positive])}@example.com", role: :viewer},
        actor: @actor
      )
      |> Ash.create!()

    scope = Scope.for_user(user)
    start_supervised!({Endpoint, []})
    tasks = start_supervised!({Task.Supervisor, name: TileWatchTasks, max_children: 8})
    Store.put_rows(source, [%{prefix: "198.51.100.0/24", tags: ["startup"]}])
    start_supervised!({BitmapIndex, name: BitmapIndex, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    start_supervised!(BitmapQueries)
    start_supervised!({WorldCache, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    {:ok, snapshot} = await(fn -> BitmapIndex.snapshot() end, &match?({:ok, _}, &1))
    await_catalog(source, ["startup"])
    world = install_world([included], snapshot.dictionary_epoch)
    {:ok, key} = TileKey.new(@version, 16, 0, 0)
    {:ok, tile} = WorldCache.fetch(key)

    {:ok, _fence, socket} =
      UserSocket
      |> socket("synthetic-bitmap-fence", %{current_scope: scope})
      |> subscribe_and_join(TopologyTileChannel, "topology:tiles", %{})

    params = %{
      "protocol" => 1,
      "layout_version" => @version,
      "query" => within_cohort(cohort, %{"facet" => "region", "value" => cohort}),
      "tiles" => [%{"z" => 16, "x" => 0, "y" => 0, "revision" => tile.revision}]
    }

    {:ok, built} = await(fn -> BitmapIndex.snapshot() end, &quiet_index?/1)
    ref = push(socket, "membership:watch", params)
    assert_reply ref, :ok, %{view_digest: digest}, 5_000
    assert_push "membership:frame", {:binary, frame}, 5_000
    assert stream_identity(socket).index_revision == built.progress.index_revision
    {sequence, _total, _wire_digest, _revision, _mask, _causal, _availability, _counts} = membership_rows(frame)
    ref = push(socket, "membership:ack", %{"sequence" => Integer.to_string(sequence), "view_digest" => digest})
    assert_reply ref, :ok, %{}, 5_000
    refute_refreshed(socket)

    # Keep periodic ticks from rebuilding the published revision while the test
    # saturates TileWatchTasks and then BitmapQueryAdmission.
    suspend_idle(socket)

    {:ok, before} = BitmapIndex.snapshot()

    assert {:ok, _} =
             Native.bitmap_index_publish(
               before.device,
               before.progress.index_revision,
               <<9::unsigned-64>>,
               [],
               true
             )

    {:ok, published} = BitmapIndex.snapshot()
    assert published.progress.index_revision == before.progress.index_revision + 1
    assert stream_identity(socket).index_revision == built.progress.index_revision
    holders = occupy_watch_tasks()

    try do
      :ok = :sys.resume(socket.channel_pid)
      refute_refreshed(socket)
      :ok = :sys.suspend(socket.channel_pid)
    after
      Enum.each(holders, &Process.exit(&1, :kill))
    end

    await(fn -> Task.Supervisor.children(TileWatchTasks) end, &(&1 == []))

    # Waiting out the whole build deadline in admission is equally transient.
    # The retained binding is rechecked within its own budget, not the spent one.
    {slots, release} = occupy_admission()

    try do
      :ok = :sys.resume(socket.channel_pid)
      start_rebuild(socket)
      # The recheck after the expired wait reads the viewer's authority. A database
      # too slow to answer it in time says nothing about the retained binding.
      stall_user_reads()
      await_rebuild(socket)
      refute_push "membership:frame", _expired_reset, 0
      assert stream_identity(socket).index_revision == built.progress.index_revision
      # Nor does a later tick whose own check goes unanswered.
      refute_refreshed(socket)
      resume_user_reads()
      assert stream_identity(socket).index_revision == built.progress.index_revision
    after
      try do
        :sys.resume(socket.channel_pid)
      catch
        :exit, _ -> :ok
      end

      release.()
    end

    Enum.each(slots, &assert({:ok, :ok} = Task.await(&1, 5_000)))
    await(fn -> Task.Supervisor.children(BitmapQueryTasks) end, &(&1 == []))

    # A refresh may itself fail transiently; the frame is kept and a later tick
    # retries, so the first frame to arrive is the published revision.
    await(
      fn ->
        refresh(socket)
        stream_identity(socket).index_revision
      end,
      &(&1 == published.progress.index_revision)
    )

    assert_push "membership:frame", {:binary, refreshed}, 5_000
    {sequence, _total, _wire_digest, _revision, _mask, _causal, _availability, _counts} = membership_rows(refreshed)
    {:ok, during} = BitmapIndex.snapshot()
    assert during.progress.index_revision == published.progress.index_revision

    ref =
      push(socket, "membership:ack", %{
        "sequence" => Integer.to_string(sequence),
        "view_digest" => digest_of(refreshed)
      })

    assert_reply ref, :ok, %{}, 5_000

    # The frame is not kept indefinitely on unanswered checks alone.
    stall_user_reads()
    expire_confirmation(socket)
    refresh(socket)
    assert_push "membership:frame", {:binary, <<"SRMO", 1, 1, _::binary>>}, 5_000
    resume_user_reads()

    # A check that answered with another assignment is not undone by the
    # unanswered check after its replacement build is refused.
    ref = push(socket, "membership:watch", params)
    assert_reply ref, :ok, %{view_digest: digest}, 5_000
    assert_push "membership:frame", {:binary, frame}, 5_000
    {sequence, _total, _wire_digest, _revision, _mask, _causal, _availability, _counts} = membership_rows(frame)
    ref = push(socket, "membership:ack", %{"sequence" => Integer.to_string(sequence), "view_digest" => digest})
    assert_reply ref, :ok, %{}, 5_000
    suspend_idle(socket)
    :ok = WorldCache.install_ordinals(world, seal_mapping(world, [], snapshot.dictionary_epoch))
    {slots, release} = occupy_admission()

    try do
      :ok = :sys.resume(socket.channel_pid)
      start_rebuild(socket)
      stall_user_reads()
      await_rebuild(socket)
      assert_push "membership:frame", {:binary, <<"SRMO", 1, 1, _::binary>>}, 0
      resume_user_reads()
    after
      release.()
    end

    Enum.each(slots, &assert({:ok, :ok} = Task.await(&1, 5_000)))
    await(fn -> Task.Supervisor.children(BitmapQueryTasks) end, &(&1 == []))
    :ok = WorldCache.install_ordinals(world, seal_mapping(world, [included], snapshot.dictionary_epoch))
    ref = push(socket, "membership:unwatch", %{})
    assert_reply ref, :ok, %{}, 5_000

    expires_at = DateTime.shift(DateTime.utc_now(), second: 8)

    Store.put_rows(source, [
      %{prefix: "192.0.2.0/25", tags: ["office"], expires_at: expires_at}
    ])

    Phoenix.PubSub.broadcast(ServiceRadar.PubSub, Loader.pubsub_topic(), {:prefix_tags_snapshot_changed, %{}})
    await_catalog(source, ["office"])
    {:ok, %{version: version, trie: trie}} = Store.capture(source)
    assert {:ok, live_ranges} = PrefixNative.label_ranges(trie, "office", 8, 4_096, 1_000)
    assert byte_size(live_ranges) > 0

    prefix_params =
      Map.put(params, "query", %{
        "prefix_tag" => %{"source" => source, "label" => "office"}
      })

    {:ok, stable} = BitmapIndex.snapshot()
    ref = push(socket, "membership:watch", prefix_params)
    assert_reply ref, :ok, %{view_digest: prefix_digest}, 5_000
    assert_push "membership:frame", {:binary, prefix_frame}, 5_000

    {sequence, _total, _wire_digest, _revision, prefix_mask, _causal, _availability, _counts} =
      membership_rows(prefix_frame)

    assert prefix_mask == <<1>>
    ref = push(socket, "membership:ack", %{"sequence" => Integer.to_string(sequence), "view_digest" => prefix_digest})
    assert_reply ref, :ok, %{}, 5_000
    # The channel's own periodic tick must not rebuild while the entry expires,
    # so its queued ticks run only once the task pool is saturated below.
    suspend_idle(socket)

    await(
      fn ->
        {:ok, %{trie: current}} = Store.capture(source)
        PrefixNative.label_ranges(current, "office", 8, 4_096, 1_000)
      end,
      &(&1 == {:ok, <<>>})
    )

    {:ok, %{version: ^version}} = Store.capture(source)
    {:ok, still} = BitmapIndex.snapshot()
    assert still.progress.index_revision == stable.progress.index_revision

    # The expired match must not survive a failed periodic rebuild as a
    # successful frame, even though the source version is unchanged.
    holders = occupy_watch_tasks()

    try do
      :ok = :sys.resume(socket.channel_pid)
      send(socket.channel_pid, :tile_tick)
      assert_push "membership:frame", {:binary, <<"SRMO", 1, 1, _::binary>>}, 5_000
      refute_push "membership:frame", _retained, 200
    after
      Enum.each(holders, &Process.exit(&1, :kill))
    end

    await(fn -> Task.Supervisor.children(TileWatchTasks) end, &(&1 == []))
    ref = push(socket, "membership:watch", prefix_params)
    assert_reply ref, :ok, _expired_binding, 5_000
    assert_push "membership:frame", {:binary, expired_frame}, 5_000

    {_sequence, _total, _wire_digest, _revision, expired_mask, _causal, _availability, _counts} =
      membership_rows(expired_frame)

    assert expired_mask == <<0>>
    {:ok, after_prefix} = BitmapIndex.snapshot()
    assert after_prefix.progress.index_revision == stable.progress.index_revision
  end

  defp await_catalog(source, labels) do
    await(
      fn -> BitmapPrefixTags.page(%{"source" => source}, <<61::256>>, System.monotonic_time(:millisecond) + 1_000) end,
      &match?({:ok, %{labels: ^labels}}, &1)
    )
  end

  # Each state reply follows the tick sent before it, so ticks never accumulate.
  defp start_rebuild(socket) do
    await(
      fn ->
        send(socket.channel_pid, :tile_tick)
        stream_task(socket)
      end,
      &is_map/1
    )
  end

  defp refute_refreshed(socket) do
    refresh(socket)
    refute_push "membership:frame", _frame, 0
  end

  # Makes every user read, and so every authority check, outlast the one-second
  # identity budget. The sandbox rolls the view back with the test. Each swap is
  # one transaction because the channel keeps reading users on its own ticks.
  defp stall_user_reads do
    swap_users([
      "ALTER TABLE platform.ng_users RENAME TO ng_users_stalled",
      """
      CREATE VIEW platform.ng_users AS
      SELECT u.* FROM platform.ng_users_stalled u CROSS JOIN LATERAL (SELECT pg_sleep(1.2)) stall
      """
    ])
  end

  defp resume_user_reads do
    swap_users([
      "DROP VIEW platform.ng_users",
      "ALTER TABLE platform.ng_users_stalled RENAME TO ng_users"
    ])
  end

  defp swap_users(statements) do
    {:ok, _} = Repo.transaction(fn -> Enum.each(statements, &Repo.query!/1) end)
  end

  defp expire_confirmation(socket) do
    :sys.replace_state(
      socket.channel_pid,
      fn channel ->
        stream = channel.assigns.bitmap_stream
        Phoenix.Socket.assign(channel, :bitmap_stream, %{stream | confirmed_at: stream.confirmed_at - 15_000})
      end,
      15_000
    )
  end

  # Fills every admission slot until the returned function releases them, so a
  # build waits out its whole deadline there.
  defp occupy_admission do
    test_pid = self()
    gate = make_ref()

    slots =
      for _ <- 1..8 do
        Task.async(fn ->
          BitmapQueryAdmission.run(
            fn ->
              send(test_pid, {:admission_slot_entered, gate, self()})

              receive do
                {:release_admission_slot, ^gate} -> :ok
              after
                60_000 -> :ok
              end
            end,
            System.monotonic_time(:millisecond) + 60_000
          )
        end)
      end

    worker_pids =
      for _ <- 1..8 do
        assert_receive {:admission_slot_entered, ^gate, pid}, 5_000
        pid
      end

    {slots, fn -> Enum.each(worker_pids, &send(&1, {:release_admission_slot, gate})) end}
  end

  defp occupy_watch_tasks do
    holders =
      Enum.reduce_while(1..8, [], fn _, acc ->
        case Task.Supervisor.start_child(TileWatchTasks, fn ->
               Process.sleep(30_000)
             end) do
          {:ok, pid} -> {:cont, [pid | acc]}
          {:error, _} -> {:halt, acc}
        end
      end)

    assert {:error, _} =
             Task.Supervisor.start_child(TileWatchTasks, fn -> :ok end)

    holders
  end

  defp digest_of(frame) do
    {_sequence, _total, digest, _revision, _mask, _causal, _availability, _counts} = membership_rows(frame)
    digest
  end
end
