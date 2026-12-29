defmodule ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Channel do
  @moduledoc false

  import Ecto.Query
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Phoenix.ChannelTest
  import ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Fixtures

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Inventory.FleetIdentity
  alias ServiceRadar.Repo
  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Topology.BitmapAuthority
  alias ServiceRadarWebNG.Topology.BitmapIndex
  alias ServiceRadarWebNG.Topology.BitmapQueries
  alias ServiceRadarWebNG.Topology.BitmapQueryTasks
  alias ServiceRadarWebNG.Topology.BitmapView
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.TileWatchTasks
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldHealth
  alias ServiceRadarWebNG.Topology.WorldOverlay
  alias ServiceRadarWebNGWeb.Endpoint
  alias ServiceRadarWebNGWeb.TopologyQueryController
  alias ServiceRadarWebNGWeb.TopologyTileChannel
  alias ServiceRadarWebNGWeb.TopologyTileController
  alias ServiceRadarWebNGWeb.UserSocket

  @endpoint Endpoint
  @version version()
  @actor actor()

  def assert_delivery(cohort) do
    included = create("sr:bitmap-map-included", %{vlan_uid: "20", is_available: true, region: cohort})
    excluded = create("sr:bitmap-map-excluded", %{vlan_uid: "30", is_available: false, region: cohort})
    create("sr:bitmap-map-unrelated", %{vlan_uid: "20", region: "outside-" <> cohort})

    user =
      User
      |> Ash.Changeset.for_create(:create, %{email: "bitmap-map-viewer@example.com", role: :viewer}, actor: @actor)
      |> Ash.create!()

    scope = Scope.for_user(user)
    start_supervised!({Endpoint, []})
    tasks = start_supervised!({Task.Supervisor, name: TileWatchTasks, max_children: 8})
    start_supervised!({BitmapIndex, name: BitmapIndex, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    start_supervised!(BitmapQueries)
    start_supervised!({WorldCache, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    {:ok, snapshot} = await(fn -> BitmapIndex.snapshot() end, &match?({:ok, _}, &1))

    world =
      install_world([included, excluded], snapshot.dictionary_epoch, [
        %{
          relation_id: "invented-filtered-connection",
          source_id: included.uid,
          target_id: excluded.uid,
          evidence_class: "direct-physical"
        }
      ])

    {:ok, key} = TileKey.new(@version, 16, 0, 0)
    {:ok, tile} = WorldCache.fetch(key)

    assert Enum.sort(Enum.map(tile.glyphs, &{&1.kind, &1.id})) ==
             Enum.sort([{:device, included.uid}, {:device, excluded.uid}])

    response = TopologyTileController.manifest(binary_conn(scope), %{})
    assert response.status == 200
    manifest = Jason.decode!(response.resp_body)
    assert manifest["bitmap_membership_protocol"] == 1
    assert manifest["bitmap_membership_protocols"] == [1, 2]
    assert manifest["world_overlay_protocol"] == 1
    assert manifest["bitmap"]["ready"]
    assert manifest["bitmap"]["query"]["tag_keys"] == ["rack"]
    vlan = Enum.find(manifest["bitmap"]["query"]["facets"], &(&1["key"] == "vlan"))
    assert vlan["label"] == "Inventory VLAN"
    assert "eq" in vlan["operators"]

    :ok = WorldCache.clear_ordinals()
    response = TopologyTileController.manifest(binary_conn(scope), %{})
    assert response.status == 200
    assert Jason.decode!(response.resp_body)["bitmap"]["reason"] == "membership_not_ready"
    :ok = WorldCache.install_ordinals(world, seal_mapping(world, [included, excluded], snapshot.dictionary_epoch))

    {:ok, _fence, socket} =
      UserSocket
      |> socket("synthetic-bitmap-viewer", %{current_scope: scope})
      |> subscribe_and_join(TopologyTileChannel, "topology:tiles", %{})

    params = %{
      "protocol" => 1,
      "layout_version" => @version,
      "query" => within_cohort(cohort, %{"facet" => "vlan", "value" => "20"}),
      "tiles" => [%{"z" => 16, "x" => 0, "y" => 0, "revision" => tile.revision}]
    }

    too_deep = Enum.reduce(1..9, %{"facet" => "vlan", "value" => "20"}, fn _, child -> %{"all" => [child]} end)

    for {expression, status, error} <- [
          {%{"facet" => "undeclared", "value" => "example"}, 422, "unsupported_query"},
          {%{"facet" => "vendor", "prefix" => "Example "}, 400, "invalid_query"},
          {too_deep, 413, "query_budget"}
        ] do
      query = TopologyQueryController.create(binary_conn(scope), %{"expression" => expression})

      selected =
        TopologyTileController.search(binary_conn(scope), %{
          "device_id" => included.uid,
          "query" => Jason.encode!(expression)
        })

      for response <- [query, selected] do
        assert response.status == status
        assert Jason.decode!(response.resp_body) == %{"error" => error}
        assert Plug.Conn.get_resp_header(response, "retry-after") == []
      end
    end

    ref = push(socket, "membership:watch", params)
    assert_reply ref, :ok, %{view_digest: digest, projection: %{mapped: 2, total: 2}}, 5_000
    assert_push "membership:frame", {:binary, frame}, 5_000
    {sequence, total, wire_digest, revision, mask, causal, availability, counts} = membership_rows(frame)
    assert total == 1
    assert wire_digest == digest
    assert revision == tile.revision
    assert causal == <<3, 3>>
    expected = for glyph <- tile.glyphs, do: if(glyph.id == included.uid, do: 1, else: 0)
    assert :binary.bin_to_list(mask) == expected
    assert for(<<count::little-32 <- counts>>, do: count) == expected
    assert :binary.bin_to_list(availability) == Enum.map(expected, &if(&1 == 1, do: 0, else: 2))
    assert {:ok, %{world: ^world}} = WorldCache.world()

    # No second frame is queued while the client owes an acknowledgement.
    send(socket.channel_pid, :tile_tick)
    refute_push "membership:frame", _frame, 100

    ref = push(socket, "membership:ack", %{"sequence" => Integer.to_string(sequence), "view_digest" => digest})
    assert_reply ref, :ok, %{}, 5_000
    ref = push(socket, "membership:unwatch", %{})
    assert_reply ref, :ok, %{}, 5_000
    send(socket.channel_pid, :tile_tick)
    refute_push "membership:frame", _frame, 100

    # Both native owners execute behind the real channel. The same edge is
    # excluded when only one endpoint matches, included when both match.
    assert length(tile.flow_edges) == 1

    for {query, expected} <- [{params["query"], 0}, {within_cohort(cohort, %{"all" => []}), 1}] do
      ref = push(socket, "membership:watch", %{params | "protocol" => 2, "query" => query})
      assert_reply ref, :ok, %{view_digest: edge_digest}, 5_000
      assert edge_digest != digest
      assert_push "membership:frame", {:binary, edge_frame}, 5_000
      assert <<"SRMO", 2, 0, _::binary>> = edge_frame
      footer_offset = byte_size(edge_frame) - 6
      assert <<_::binary-size(^footer_offset), 1::little-16, ^expected::little-32>> = edge_frame
      ref = push(socket, "membership:unwatch", %{})
      assert_reply ref, :ok, %{}, 5_000
    end

    stale = put_in(params, ["tiles"], [%{"z" => 16, "x" => 0, "y" => 0, "revision" => String.duplicate("f", 64)}])
    ref = push(socket, "membership:watch", stale)
    assert_reply ref, :error, %{reason: "source_changed"}, 5_000
    refute_push "membership:frame", _frame, 100

    # Geometry that blocks inside the admitted worker cannot outlive the build deadline.
    started = System.monotonic_time(:millisecond)
    :ok = :sys.suspend(WorldCache)

    try do
      assert {:error, :query_timeout} = BitmapView.build(scope, params, sequence + 1)
      assert System.monotonic_time(:millisecond) - started < 2_000
      assert [] = Task.Supervisor.children(BitmapQueryTasks)
    after
      :sys.resume(WorldCache)
    end

    # The next tick delivers the replacement. An identical mapping keeps the built identity.
    ref = push(socket, "membership:watch", params)
    assert_reply ref, :ok, %{view_digest: rebuilt_digest}, 5_000
    assert_push "membership:frame", {:binary, rebuilt_frame}, 5_000
    built_identity = assert_delivered_identity(socket, scope)
    {rebuilt_sequence, _, _, _, _, _, _, _} = membership_rows(rebuilt_frame)

    ref =
      push(socket, "membership:ack", %{
        "sequence" => Integer.to_string(rebuilt_sequence),
        "view_digest" => rebuilt_digest
      })

    assert_reply ref, :ok, %{}, 5_000

    fn ->
      {:ok, identical} = TopologyAtlas.new_ordinals(world, snapshot.dictionary_epoch)

      {:ok, _} =
        TopologyAtlas.apply_ordinals(world, identical, [
          {included.uid, FleetIdentity.device_ordinal(included.uid)},
          {excluded.uid, FleetIdentity.device_ordinal(excluded.uid)}
        ])

      {:ok, _} = TopologyAtlas.seal_ordinals(world, identical)
      assert :ok = WorldCache.install_ordinals(world, identical)
    end
    |> Task.async()
    |> Task.await(5_000)

    :erlang.garbage_collect(Process.whereis(WorldCache))
    send(socket.channel_pid, :tile_tick)
    refute_push "membership:frame", _identical, 200
    assert stream_identity(socket).assignment == built_identity.assignment

    install = &(:ok = WorldCache.install_ordinals(world, seal_mapping(world, &1, snapshot.dictionary_epoch)))
    replace_in_place(socket, params, fn -> install.([included]) end, fn -> install.([included, excluded]) end)
    replaced = assert_delivered_identity(socket, scope)
    assert replaced.assignment != built_identity.assignment
    assert replaced.authority == built_identity.authority

    health = start_supervised!({WorldHealth, cache: WorldCache, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    {:ok, health_snapshot} = await(fn -> WorldHealth.snapshot(health) end, &match?({:ok, _}, &1))
    refute Map.has_key?(health_snapshot, :ordinals)

    start_supervised!(
      {WorldOverlay,
       name: WorldOverlay, cache: WorldCache, health: health, task_supervisor: tasks, pubsub: ServiceRadar.PubSub}
    )

    # An empty real tile exercises cache/read/encoding/HTTP without depending on
    # telemetry rows; source timestamps and binary negotiation still travel.
    {:ok, empty_key} = TileKey.new(@version, 16, 1, 1)
    {:ok, empty} = WorldCache.fetch(empty_key)
    overlay_params = %{"layout_version" => @version, "z" => "16", "x" => "1", "y" => "1", "revision" => empty.revision}
    response = TopologyTileController.overlay(binary_conn(scope), overlay_params)
    assert response.status == 200
    assert <<"SRTO", _::binary>> = response.resp_body
    assert [type] = Plug.Conn.get_resp_header(response, "content-type")
    assert String.starts_with?(type, "application/vnd.serviceradar.world-overlay")
    [etag] = Plug.Conn.get_resp_header(response, "etag")
    cached = scope |> binary_conn() |> Plug.Conn.put_req_header("if-none-match", etag)
    assert TopologyTileController.overlay(cached, overlay_params).status == 304

    # Each held worker completes against the current binding; the change made
    # before the channel processes that queued result must stop its delivery.
    # Every case runs on a freshly joined channel, whose first periodic refresh
    # is at least five seconds away and so cannot reorder ahead of the result.
    socket = rejoin(socket, scope)
    expired_ref = hold_completed_watch(socket, params)
    held = make_ref()
    Process.send_after(self(), {:deadline_elapsed, held}, 1_100)
    assert_receive {:deadline_elapsed, ^held}, 2_000
    :ok = :sys.resume(socket.channel_pid)
    assert_reply expired_ref, :error, %{reason: "query_timeout"}, 5_000
    refute_push "membership:frame", _expired_frame, 200

    # Seal the replacement before holding so DB lookups cannot spend the held
    # watch's one-second deadline; only its installation lands in that window.
    # Deliberate expiry is asserted separately above.
    remapping = seal_mapping(world, [included, excluded], snapshot.dictionary_epoch)
    socket = rejoin(socket, scope)
    remapped_ref = hold_completed_watch(socket, params)
    :ok = WorldCache.install_ordinals(world, remapping)
    :ok = :sys.resume(socket.channel_pid)
    assert_reply remapped_ref, :error, %{reason: "source_changed"}, 5_000
    refute_push "membership:frame", _remapped_frame, 200

    # A direct status write revokes read-time authority without the audit and
    # session-revocation side effects of :deactivate, which the owner test above
    # covers; those would otherwise spend the held watch's one-second deadline.
    socket = rejoin(socket, scope)
    revoked_ref = hold_completed_watch(socket, params)
    {1, _} = Repo.update_all(from(u in User, where: u.id == ^user.id), set: [status: :inactive])
    :ok = :sys.resume(socket.channel_pid)
    assert_reply revoked_ref, :error, %{reason: "forbidden"}, 5_000
    refute_push "membership:frame", _revoked_frame, 200
    assert TopologyTileController.overlay(cached, overlay_params).status == 403
    monitor = Process.monitor(socket.channel_pid)
    send(socket.channel_pid, :tile_tick)
    assert_push "topology_error", %{reason: "forbidden"}, 5_000
    assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, 5_000
  end

  # Changes the assignment under an idle stream, so no rebuild of the previous
  # one is taken for its replacement. A replacement that misses the build budget
  # withdraws the frame instead; the viewer then watches again, and the same
  # change is repeated from the previous assignment.
  defp replace_in_place(socket, params, replace, restore, attempts \\ 5) do
    suspend_idle(socket)
    replace.()
    :ok = :sys.resume(socket.channel_pid)

    await(
      fn ->
        refresh(socket)
        stream(socket)
      end,
      &(&1.awaiting || is_nil(&1.metadata))
    )

    assert_push "membership:frame", {:binary, <<"SRMO", 1, kind, _::binary>>}, 0

    cond do
      kind == 0 ->
        :ok

      attempts == 1 ->
        flunk("the channel withdrew every frame instead of replacing it")

      true ->
        restore.()
        ref = push(socket, "membership:watch", params)
        assert_reply ref, :ok, %{view_digest: digest}, 5_000
        assert_push "membership:frame", {:binary, frame}, 5_000
        {sequence, _total, ^digest, _revision, _mask, _causal, _availability, _counts} = membership_rows(frame)
        ref = push(socket, "membership:ack", %{"sequence" => Integer.to_string(sequence), "view_digest" => digest})
        assert_reply ref, :ok, %{}, 5_000
        replace_in_place(socket, params, replace, restore, attempts - 1)
    end
  end

  defp rejoin(socket, scope) do
    # Leaving a linked channel exits it with {:shutdown, :left}, which would
    # take the test down; only this intentional teardown is unlinked.
    Process.unlink(socket.channel_pid)
    monitor = Process.monitor(socket.channel_pid)
    ref = leave(socket)
    assert_reply ref, :ok, %{}, 5_000
    assert_receive {:DOWN, ^monitor, :process, _pid, {:shutdown, :left}}, 5_000

    {:ok, _fence, socket} =
      UserSocket
      |> socket("synthetic-bitmap-viewer", %{current_scope: scope})
      |> subscribe_and_join(TopologyTileChannel, "topology:tiles", %{})

    socket
  end

  # Returns with the watch worker finished and its result queued behind a
  # suspended channel; the caller resumes the channel after changing state.
  defp hold_completed_watch(socket, params) do
    :ok = :sys.suspend(BitmapIndex)

    try do
      ref = push(socket, "membership:watch", params)
      %{pid: worker} = await(fn -> stream_task(socket) end, &is_map/1)
      worker_monitor = Process.monitor(worker)
      :ok = :sys.suspend(socket.channel_pid)
      :ok = :sys.resume(BitmapIndex)
      assert_receive {:DOWN, ^worker_monitor, :process, _pid, :normal}, 5_000
      ref
    after
      :sys.resume(BitmapIndex)
    end
  end

  defp assert_delivered_identity(socket, scope) do
    identity = stream_identity(socket)
    {:ok, %{manifest: manifest, ordinals: %{info: info}}} = WorldCache.world()
    {:ok, snapshot} = BitmapIndex.snapshot()
    {:ok, authority} = BitmapAuthority.current(scope)

    assert identity.layout_version == manifest.layout_version
    assert identity.generation == manifest.generation
    assert identity.world_epoch == info.dictionary_epoch
    assert identity.assignment == info.assignment
    assert identity.dictionary_epoch == snapshot.dictionary_epoch
    assert identity.index_epoch == snapshot.index_epoch
    assert identity.index_revision == snapshot.progress.index_revision
    assert identity.authority == authority
    identity
  end
end
