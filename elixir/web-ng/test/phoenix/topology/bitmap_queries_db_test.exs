Code.require_file("bitmap_queries/fixtures.exs", __DIR__)
Code.require_file("bitmap_queries/channel.exs", __DIR__)
Code.require_file("bitmap_queries/prefix.exs", __DIR__)

defmodule ServiceRadarWebNG.Topology.BitmapQueriesDBTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Fixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.FleetIdentity
  alias ServiceRadar.Repo
  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Topology.BitmapIndex
  alias ServiceRadarWebNG.Topology.BitmapQueries
  alias ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Channel
  alias ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Prefix
  alias ServiceRadarWebNG.Topology.BitmapSelection
  alias ServiceRadarWebNG.Topology.BitmapSource
  alias ServiceRadarWebNG.Topology.Native
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldDetailGuards
  alias ServiceRadarWebNG.Topology.WorldDetailTasks
  alias ServiceRadarWebNG.Topology.WorldOverlay
  alias ServiceRadarWebNG.Topology.WorldTile
  alias ServiceRadarWebNGWeb.Endpoint
  alias ServiceRadarWebNGWeb.TopologyQueryController
  alias ServiceRadarWebNGWeb.TopologyTileController

  @version version()
  @moduletag :topology_atlas_db
  @actor actor()

  setup do
    :ok = Sandbox.checkout(Repo, isolation: "REPEATABLE READ")
    :ok = Sandbox.mode(Repo, {:shared, self()})

    previous =
      Map.new(
        [:god_view_enabled, :bitmap_tag_keys],
        &{&1, Application.fetch_env(:serviceradar_web_ng, &1)}
      )

    Application.put_env(:serviceradar_web_ng, :god_view_enabled, true)
    Application.put_env(:serviceradar_web_ng, :bitmap_tag_keys, ["rack"])

    on_exit(fn ->
      Sandbox.mode(Repo, :manual)

      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:serviceradar_web_ng, key, value)
        {key, :error} -> Application.delete_env(:serviceradar_web_ng, key)
      end)
    end)

    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    # Channel joins subscribe through the endpoint's own PubSub server.
    if is_nil(Process.whereis(ServiceRadarWebNG.PubSub)) do
      start_supervised!(Supervisor.child_spec({Phoenix.PubSub, name: ServiceRadarWebNG.PubSub}, id: :web_pubsub))
    end

    %{cohort: "bitmap-query-" <> Ecto.UUID.generate()}
  end

  test "typed source projects canonical fields and configured scalar tags without retaining arbitrary device payloads", %{
    cohort: cohort
  } do
    tag_keys = ["rack", "maintenance", "flag", "count", "ratio", "label", "nested", "list", "empty"]
    Application.put_env(:serviceradar_web_ng, :bitmap_tag_keys, tag_keys)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :bitmap_tag_keys, ["rack"]) end)

    scalar_tags = %{
      "rack" => "example-rack",
      "unconfigured" => String.duplicate("q", 100_000),
      "maintenance" => true,
      "flag" => false,
      "count" => 0,
      "ratio" => 1.5,
      "label" => "true",
      "nested" => %{"child" => true},
      "list" => ["true"],
      "empty" => nil
    }

    device =
      create("sr:bitmap-source", %{
        vendor_name: " ExampleVendor ",
        region: cohort,
        vlan_uid: "example-vlan",
        type_id: 10,
        os: %{"name" => "ExampleOS", "version" => "2", "unused" => String.duplicate("z", 100_000)},
        tags: scalar_tags,
        is_available: false
      })

    ordinal = FleetIdentity.device_ordinal(device.uid)
    assert {:ok, facets} = BitmapSource.supported_facets(:device)
    assert {:ok, [{^ordinal, true, values}]} = BitmapSource.fetch([ordinal], facets)

    assert Map.new(values) == %{
             "vendor" => "ExampleVendor",
             "region" => cohort,
             "vlan" => "example-vlan",
             "device_class" => "10",
             "os_name" => "ExampleOS",
             "os_version" => "2",
             "availability" => "unavailable",
             "tag:rack" => "example-rack",
             "tag:maintenance" => "true",
             "tag:flag" => "false",
             "tag:count" => "0",
             "tag:ratio" => "1.5",
             "tag:label" => "true"
           }

    twin =
      create("sr:bitmap-source-text", %{
        region: cohort,
        tags: %{
          "maintenance" => "true",
          "flag" => "false",
          "count" => "0",
          "ratio" => "1.5",
          "label" => "true"
        },
        is_available: true
      })

    retained =
      create("sr:bitmap-source-retained", %{
        region: cohort,
        tags: %{"rack" => "other", "nested" => %{"child" => true}, "list" => ["true"], "empty" => nil},
        is_available: true
      })

    create("sr:bitmap-source-unrelated", %{region: "outside-" <> cohort, tags: scalar_tags})
    create("sr:bitmap-source-unrelated-missing", %{region: "outside-" <> cohort})

    twin_ordinal = FleetIdentity.device_ordinal(twin.uid)
    retained_ordinal = FleetIdentity.device_ordinal(retained.uid)
    assert {:ok, [{^retained_ordinal, true, retained_values}]} = BitmapSource.fetch([retained_ordinal], facets)
    retained_values = Map.new(retained_values)
    assert retained_values["tag:rack"] == "other"
    refute Map.has_key?(retained_values, "tag:nested")
    refute Map.has_key?(retained_values, "tag:list")
    refute Map.has_key?(retained_values, "tag:empty")
    refute Map.has_key?(retained_values, "tag:maintenance")

    user =
      User
      |> Ash.Changeset.for_create(:create, %{email: "bitmap-scalar-tags@example.com", role: :viewer}, actor: @actor)
      |> Ash.create!()

    scope = Scope.for_user(user)
    start_supervised!({Endpoint, []})
    tasks = start_supervised!({Task.Supervisor, max_children: 1})
    owner = start_supervised!({BitmapIndex, name: BitmapIndex, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    start_supervised!(BitmapQueries)
    await(fn -> BitmapIndex.snapshot(owner) end, &quiet_index?/1)

    assert_ordinals = fn expression, expected ->
      params = %{"expression" => within_cohort(cohort, expression), "limit" => 16}

      assert {:ok, %{ordinals: ordinals, total: total}} = BitmapQueries.run(scope, params)
      assert total == length(expected)
      assert Enum.sort(ordinals) == Enum.sort(expected)
    end

    assert_ordinals.(%{"facet" => "tag:maintenance", "value" => "true"}, [ordinal, twin_ordinal])
    assert_ordinals.(%{"facet" => "tag:flag", "value" => "false"}, [ordinal, twin_ordinal])
    assert_ordinals.(%{"facet" => "tag:count", "value" => "0"}, [ordinal, twin_ordinal])
    assert_ordinals.(%{"facet" => "tag:ratio", "value" => "1.5"}, [ordinal, twin_ordinal])
    assert_ordinals.(%{"facet" => "tag:label", "value" => "true"}, [ordinal, twin_ordinal])
    assert_ordinals.(%{"facet" => "tag:count", "prefix" => "0"}, [ordinal, twin_ordinal])
    assert_ordinals.(%{"facet" => "tag:ratio", "prefix" => "1"}, [ordinal, twin_ordinal])

    assert_ordinals.(
      %{"except" => %{"facet" => "tag:maintenance", "value" => "true"}},
      [retained_ordinal]
    )

    Repo.update_all(
      from(d in Device, where: d.uid == ^device.uid),
      set: [tags: Map.delete(scalar_tags, "maintenance")]
    )

    rescan(owner)
    assert_ordinals.(%{"facet" => "tag:maintenance", "value" => "true"}, [twin_ordinal])

    assert_ordinals.(
      %{"except" => %{"facet" => "tag:maintenance", "value" => "true"}},
      [ordinal, retained_ordinal]
    )

    Repo.update_all(from(d in Device, where: d.uid == ^device.uid), set: [tags: scalar_tags])

    Repo.update_all(from(d in Device, where: d.uid == ^device.uid), set: [source_retired_at: DateTime.utc_now()])
    assert {:ok, [{^ordinal, false, []}]} = BitmapSource.fetch([ordinal], facets)
    assert FleetIdentity.device_ordinal(device.uid) == ordinal
    Repo.update_all(from(d in Device, where: d.uid == ^device.uid), set: [source_retired_at: nil])
    assert {:ok, [{^ordinal, true, ^values}]} = BitmapSource.fetch([ordinal], facets)

    device
    |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "synthetic bitmap lifecycle"}, actor: @actor)
    |> Ash.update!()

    assert {:ok, [{^ordinal, false, []}]} = BitmapSource.fetch([ordinal], facets)
    assert {:ok, %{entries: identities}} = BitmapSource.identity_page(ordinal - 1)
    assert {device.uid, ordinal} in identities

    # A reserved identity from an older writer remains durable even though
    # service components are outside the network-device query universe.
    component = create("serviceradar:bitmap-" <> Ecto.UUID.generate(), %{})

    %{rows: [[reserved]]} =
      Repo.query!(
        """
        INSERT INTO platform.device_fleet_ordinals(uid) VALUES ($1)
        ON CONFLICT (uid) DO UPDATE SET uid = EXCLUDED.uid
        RETURNING ordinal
        """,
        [component.uid]
      )

    assert {:ok, []} = BitmapSource.resolve_ids([component.uid])
    assert {:ok, [{^reserved, false, []}]} = BitmapSource.fetch([reserved], facets)
    assert {:ok, %{entries: identities}} = BitmapSource.identity_page(reserved - 1)
    refute Enum.any?(identities, fn {uid, _} -> uid == component.uid end)

    assert %{rows: [[^reserved]]} =
             Repo.query!("SELECT ordinal FROM platform.device_fleet_ordinals WHERE uid = $1", [component.uid])
  end

  test "real owner repairs unhinted writes, pages current membership, and rechecks revoked authority before delivery", %{
    cohort: cohort
  } do
    first = create("sr:bitmap-first", %{vendor_name: "example-a", region: cohort})
    removed = create("sr:bitmap-removed", %{vendor_name: "example-a", region: cohort})
    excluded = create("sr:bitmap-excluded", %{vendor_name: "example-b", region: cohort})
    create("sr:bitmap-unrelated", %{vendor_name: "example-a", region: "outside-" <> cohort})

    user =
      User
      |> Ash.Changeset.for_create(:create, %{email: "bitmap-viewer@example.com", role: :viewer}, actor: @actor)
      |> Ash.create!()

    scope = Scope.for_user(user)
    start_supervised!({Endpoint, []})
    tasks = start_supervised!({Task.Supervisor, max_children: 1})
    owner = start_supervised!({BitmapIndex, name: BitmapIndex, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    start_supervised!(BitmapQueries)
    await(fn -> BitmapIndex.snapshot(owner) end, &quiet_index?/1)

    values_params = %{"facet" => "region", "search" => cohort, "limit" => "1"}
    response = TopologyQueryController.values(binary_conn(scope), values_params)
    assert response.status == 200

    assert %{"items" => [%{"value" => ^cohort, "count" => 3}], "cursor" => value_cursor} =
             Jason.decode!(response.resp_body)

    assert is_binary(value_cursor)

    expression = within_cohort(cohort, %{"facet" => "vendor", "value" => "example-a"})
    params = %{"expression" => expression, "limit" => 1, "facets" => [%{"facet" => "vendor", "value" => "example-a"}]}
    first_ordinal = FleetIdentity.device_ordinal(first.uid)

    assert {:ok, %{ordinals: [^first_ordinal], total: 2, cursor: cursor, facets: [%{count: 2}]}} =
             BitmapQueries.run(scope, params)

    assert {:error, :not_found} =
             BitmapSelection.authorize(scope, %{"query" => Jason.encode!(expression)}, [excluded.uid])

    # This raw writer emits no PubSub event. A complete keyset pass must repair
    # membership without treating modified_time or allocation order as a commit watermark.
    Repo.update_all(from(d in Device, where: d.uid == ^removed.uid), set: [vendor_name: "example-b"])
    added = create("sr:bitmap-added", %{vendor_name: "example-a", region: cohort})
    added_ordinal = FleetIdentity.device_ordinal(added.uid)
    rescan(owner)

    assert {:ok, %{ordinals: [^added_ordinal], total: 2}} =
             BitmapQueries.run(scope, Map.put(params, "cursor", cursor))

    assert {:error, :forbidden} =
             BitmapQueries.with_query(scope, expression, fn _context ->
               user |> Ash.Changeset.for_update(:deactivate, %{}, actor: @actor) |> Ash.update!()
               {:ok, :must_not_be_delivered}
             end)

    assert {:error, :forbidden} = BitmapQueries.run(scope, params)

    response = TopologyQueryController.values(binary_conn(scope), Map.put(values_params, "cursor", value_cursor))
    assert response.status == 403
    assert Jason.decode!(response.resp_body) == %{"error" => "forbidden"}

    {:ok, snapshot} = BitmapIndex.snapshot()
    Application.put_env(:serviceradar_web_ng, :god_view_enabled, false)
    assert {:error, :bitmap_disabled} = BitmapIndex.snapshot()
    assert {:ok, %{ready: false, cardinality: 0}} = Native.bitmap_index_status(snapshot.device)
  end

  test "detail traffic requires the exact page and current authority even on a cache hit" do
    first = create("sr:invented-oak", %{is_available: true})
    second = create("sr:invented-ash", %{is_available: true})

    user =
      User
      |> Ash.Changeset.for_create(:create, %{email: "forest-view@example.com", role: :viewer}, actor: @actor)
      |> Ash.create!()

    scope = Scope.for_user(user)
    tasks = start_supervised!({Task.Supervisor, max_children: 4})

    for name <- [WorldDetailGuards, WorldDetailTasks] do
      start_supervised!(Supervisor.child_spec({Task.Supervisor, name: name, max_children: 4}, id: name))
    end

    start_supervised!({WorldCache, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})

    install_world([first, second], <<92::128>>, [
      %{relation_id: "invented-branch", source_id: first.uid, target_id: second.uid, evidence_class: "direct-physical"}
    ])

    start_supervised!(
      {WorldOverlay,
       name: WorldOverlay, cache: WorldCache, health: nil, task_supervisor: tasks, pubsub: ServiceRadar.PubSub}
    )

    params = %{"kind" => "neighborhood", "id" => first.uid, "generation" => "1", "layout_version" => @version}
    scene = TopologyTileController.scene(binary_conn(scope), params)
    assert scene.status == 200
    assert <<"ARROW1", _::binary>> = scene.resp_body
    [revision] = Plug.Conn.get_resp_header(scene, "x-sr-topology-traffic-revision")
    [level] = Plug.Conn.get_resp_header(scene, "x-sr-topology-level-id")
    traffic = Map.put(params, "traffic_revision", revision)
    before = System.system_time(:millisecond)
    response = TopologyTileController.scene(binary_conn(scope), traffic)
    assert response.status == 200
    [served_at] = Plug.Conn.get_resp_header(response, "x-sr-topology-server-time")
    assert String.to_integer(served_at) in before..System.system_time(:millisecond)

    assert %{"level_id" => ^level, "generation" => 1, "revision" => ^revision, "rates" => [[nil, nil, nil, nil]]} =
             Jason.decode!(response.resp_body)

    [etag] = Plug.Conn.get_resp_header(response, "etag")
    refute [etag] == Plug.Conn.get_resp_header(scene, "etag")
    cached = scope |> binary_conn() |> Plug.Conn.put_req_header("if-none-match", etag)
    not_modified = TopologyTileController.scene(cached, traffic)
    assert not_modified.status == 304
    [revalidated_at] = Plug.Conn.get_resp_header(not_modified, "x-sr-topology-server-time")
    assert String.to_integer(revalidated_at) >= String.to_integer(served_at)
    assert TopologyTileController.scene(cached, %{traffic | "id" => second.uid}).status == 409
    assert TopologyTileController.scene(cached, %{traffic | "generation" => "2"}).status == 409
    assert TopologyTileController.scene(cached, Map.put(traffic, "query", "{}")).status == 422
    {1, _} = Repo.update_all(from(u in User, where: u.id == ^user.id), set: [status: :inactive])
    assert TopologyTileController.scene(cached, traffic).status == 403
  end

  test "real channel projects admitted Arrow rows and binary HTTP preserves authority before cached delivery", %{
    cohort: cohort
  } do
    Channel.assert_delivery(cohort)
  end

  # The prefix entry's expiry and the stalled reads below take real seconds.
  @tag timeout: 120_000
  test "accepted membership follows the built revision and recomputes a named prefix tag without a new publication", %{
    cohort: cohort
  } do
    Prefix.assert_refresh(cohort)
  end

  test "tile HTTP classifies failures for a current viewer and refuses relayout without network management" do
    user =
      User
      |> Ash.Changeset.for_create(
        :create,
        %{email: "bitmap-tile-status-#{System.unique_integer([:positive])}@example.com", role: :viewer},
        actor: @actor
      )
      |> Ash.create!()

    scope = Scope.for_user(user)
    tile = fn version, z -> %{"layout_version" => version, "z" => Integer.to_string(z), "x" => "0", "y" => "0"} end
    overlay = fn revision -> Map.put(tile.(@version, 0), "revision", revision) end

    http = fn action, params ->
      conn = apply(TopologyTileController, action, [binary_conn(scope), params])
      {conn.status, Jason.decode!(conn.resp_body), Plug.Conn.get_resp_header(conn, "retry-after")}
    end

    assert {403, %{"error" => "forbidden"}, []} = http.(:relayout, %{})
    assert {400, %{"error" => "invalid_revision"}, []} = http.(:overlay, overlay.(String.duplicate("A", 64)))
    assert {503, %{"error" => "world_unavailable"}, ["1"]} = http.(:overlay, overlay.(String.duplicate("a", 64)))
    assert {503, %{"error" => "world_unavailable"}, ["1"]} = http.(:search, %{"device_id" => "synthetic"})

    start_supervised!({__MODULE__.Upstream, name: WorldOverlay, reply: {:error, :overlay_budget_exceeded}})
    assert {413, %{"error" => "topology_budget_exceeded"}, []} = http.(:overlay, overlay.(String.duplicate("b", 64)))
    stop_supervised!(__MODULE__.Upstream)

    start_supervised!({__MODULE__.Upstream, name: WorldCache, reply: {:error, :tile_budget_exceeded}})
    assert {413, %{"error" => "topology_budget_exceeded"}, []} = http.(:show, tile.(@version, 0))
    stop_supervised!(__MODULE__.Upstream)

    tasks = start_supervised!({Task.Supervisor, max_children: 4})
    start_supervised!({WorldCache, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    {:ok, builder} = TopologyAtlas.new_builder(@version, 16)

    :ok =
      TopologyAtlas.add_positions(builder, [
        %{
          device_id: "sr:bitmap-tile-status",
          label: "Synthetic device",
          x: 20,
          y: 20,
          min_zoom: 0,
          parent_id: nil,
          component_id: "invented-bitmap-component",
          component_z: 1,
          component_x: 0,
          component_y: 0,
          placement_depth: 4,
          active: true
        }
      ])

    {:ok, world} = TopologyAtlas.finish_world(builder)
    manifest = %{layout_version: @version, generation: 1, zmax: 0}

    prepared =
      Map.new(TileKey.low_zoom(manifest), fn key ->
        {:ok, built} = WorldTile.build(world, key)
        {key, built}
      end)

    :ok = WorldCache.install(world, manifest, prepared)

    assert {409, %{"error" => "layout_changed"}, []} =
             http.(:show, tile.("00000000-0000-4000-8000-000000000614", 3))

    assert {400, %{"error" => "invalid_tile"}, []} = http.(:show, tile.(@version, 3))
  end

  # Queries run in one-second tasks. Polling them during a scan can kill a
  # task holding the shared sandbox connection and roll back the whole test.
  # Wait on the owner, then check the real page and its authority exactly once.
  defp rescan(owner) do
    {:ok, previous} = await(fn -> BitmapIndex.snapshot(owner) end, &quiet_index?/1)
    send(owner, :devices_rescan)

    await(fn -> BitmapIndex.snapshot(owner) end, fn
      {:ok, current} = result ->
        quiet_index?(result) and current.progress.last_reconciled_at != previous.progress.last_reconciled_at

      _ ->
        false
    end)
  end
end

defmodule ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Upstream do
  @moduledoc false
  use GenServer

  def start_link(opts) do
    GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :reply), name: Keyword.fetch!(opts, :name))
  end

  @impl true
  def init(reply), do: {:ok, reply}

  @impl true
  def handle_call(_request, _from, reply), do: {:reply, reply, reply}
end
