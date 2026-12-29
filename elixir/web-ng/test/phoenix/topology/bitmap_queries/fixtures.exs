defmodule ServiceRadarWebNG.Topology.BitmapQueriesDBTest.Fixtures do
  @moduledoc false

  import ExUnit.Assertions
  import Phoenix.ChannelTest

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.FleetIdentity
  alias ServiceRadar.NetworkDiscovery.World
  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldTile

  @version "00000000-0000-4000-8000-000000000613"
  @actor SystemActor.system(:bitmap_query_database_test)

  def version, do: @version
  def actor, do: @actor

  # Suspends the channel with no build running and no frame awaiting an ack. A
  # periodic tick that raced the caller's ack is delivered and acknowledged first.
  def suspend_idle(socket) do
    await_rebuild(socket)
    :ok = :sys.suspend(socket.channel_pid)

    case :sys.get_state(socket.channel_pid).assigns.bitmap_stream do
      %{task: nil, awaiting: nil} ->
        :ok

      %{awaiting: nil} ->
        :ok = :sys.resume(socket.channel_pid)
        suspend_idle(socket)

      _unacknowledged ->
        :ok = :sys.resume(socket.channel_pid)
        assert_push "membership:frame", {:binary, frame}, 5_000
        {sequence, _total, digest, _revision, _mask, _causal, _availability, _counts} = membership_rows(frame)
        ref = push(socket, "membership:ack", %{"sequence" => Integer.to_string(sequence), "view_digest" => digest})
        assert_reply ref, :ok, %{}, 5_000
        suspend_idle(socket)
    end
  end

  # A tick blocks the channel for its authority reads and identity checks.
  def stream(socket), do: :sys.get_state(socket.channel_pid, 15_000).assigns.bitmap_stream
  def stream_task(socket), do: stream(socket).task

  # Runs one refresh to its end. Whatever it pushed precedes the state replies, so
  # the caller can judge the mailbox without waiting for a frame that never comes.
  def refresh(socket) do
    send(socket.channel_pid, :tile_tick)
    await_rebuild(socket)
  end

  def await_rebuild(socket), do: await(fn -> stream_task(socket) end, &is_nil/1)

  def stream_identity(socket) do
    %{identity: {:ok, identity}} = stream(socket)
    identity
  end

  def quiet_index?({:ok, %{progress: %{pending_dirty: 0, reconciling: false, source_error: false}}}), do: true
  def quiet_index?(_snapshot), do: false

  def install_world(devices, epoch, relations \\ []) do
    {:ok, builder} = TopologyAtlas.new_builder(@version, 16)

    positions =
      devices
      |> Enum.with_index(1)
      |> Enum.map(fn {device, n} ->
        %{
          device_id: device.uid,
          label: "Synthetic device",
          x: n * 20,
          y: n * 20,
          min_zoom: 0,
          parent_id: nil,
          component_id: "invented-bitmap-component",
          component_z: 1,
          component_x: 0,
          component_y: 0,
          placement_depth: 4,
          active: true
        }
      end)

    :ok = TopologyAtlas.add_positions(builder, positions)
    :ok = TopologyAtlas.add_relations(builder, relations)
    {:ok, world} = TopologyAtlas.finish_world(builder)
    publish_layout(positions)
    manifest = %{layout_version: @version, generation: 1, zmax: 16}

    prepared =
      Map.new(TileKey.low_zoom(manifest), fn key ->
        {:ok, tile} = WorldTile.build(world, key)
        {key, tile}
      end)

    :ok = WorldCache.install(world, manifest, prepared)
    :ok = WorldCache.install_ordinals(world, seal_mapping(world, devices, epoch))
    world
  end

  # Device search authorizes against the persisted active layout before the
  # cached world, so the boxed sandbox publishes the same positions through the
  # real staging and activation owners. The sandbox rolls them back.
  defp publish_layout(positions) do
    previous =
      case World.active_manifest(:system) do
        {:ok, %{generation: generation}} -> generation
        {:error, :not_ready} -> 0
      end

    metadata = %{source_digest: "invented-bitmap-query", node_count: length(positions), relation_count: 0}
    :ok = World.stage_candidate(@version, metadata, positions, [])
    {:ok, %{layout_version: @version}} = World.activate_relayout(previous, @version)
  end

  def seal_mapping(world, devices, epoch) do
    # A retired mapping holds its slot until its last reader releases it.
    {:ok, mapping} = await(fn -> TopologyAtlas.new_ordinals(world, epoch) end, &match?({:ok, _}, &1))

    {:ok, _} =
      TopologyAtlas.apply_ordinals(world, mapping, Enum.map(devices, &{&1.uid, FleetIdentity.device_ordinal(&1.uid)}))

    {:ok, _} = TopologyAtlas.seal_ordinals(world, mapping)
    mapping
  end

  def binary_conn(scope) do
    :get
    |> Plug.Test.conn("/")
    |> Plug.Conn.assign(:current_scope, scope)
    |> Plug.Conn.put_req_header("accept", "application/vnd.serviceradar.world-overlay")
  end

  # Decode only this test's one-tile SRMO wire contract independently of the
  # production encoder; expected membership comes from the invented inventory.
  def membership_rows(frame) do
    <<"SRMO", 1, 0, 0::little-16, size::little-32, sequence::little-64, total::little-32, rest::binary>> = frame
    assert size == byte_size(frame)

    {fields, rest} =
      Enum.map_reduce(1..7, rest, fn _, <<length::little-16, tail::binary>> ->
        <<value::binary-size(^length), tail::binary>> = tail
        {value, tail}
      end)

    <<count, rest::binary>> = rest
    rest = skip_prefix_sources(rest, count)

    <<1, 16, 0::little-32, 0::little-32, length::little-16, rest::binary>> = rest
    <<revision::binary-size(^length), rows::little-16, rest::binary>> = rest
    <<mask::binary-size(^rows), causal::binary-size(^rows), availability::binary-size(^rows), counts::binary>> = rest
    assert byte_size(counts) == rows * 4
    {sequence, total, Enum.at(fields, 4), revision, mask, causal, availability, counts}
  end

  defp skip_prefix_sources(rest, 0), do: rest

  defp skip_prefix_sources(<<length::little-16, tail::binary>>, count) when count in 1..32 do
    <<_source::binary-size(^length), _version::little-64, tail::binary>> = tail
    skip_prefix_sources(tail, count - 1)
  end

  def create(uid, attrs) do
    Device |> Ash.Changeset.for_create(:create, Map.put(attrs, :uid, uid), actor: @actor) |> Ash.create!()
  end

  def within_cohort(cohort, expression), do: %{"all" => [%{"facet" => "region", "value" => cohort}, expression]}

  def await(read, predicate, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 15_000
    result = read.()

    cond do
      predicate.(result) ->
        result

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("bitmap owner did not converge: #{inspect(result)}")

      true ->
        Process.sleep(25)
        await(read, predicate, deadline)
    end
  end
end
