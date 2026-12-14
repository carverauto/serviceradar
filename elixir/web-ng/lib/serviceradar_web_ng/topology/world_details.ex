defmodule ServiceRadarWebNG.Topology.WorldDetails do
  @moduledoc """
  Bounded picking reads over the accepted world and current authorized inventory.

  A request pins the publication seen by the picker and, for an aggregate, the
  encoded tile revision. Native selectors are obtained from the server cache;
  a client cannot invent aggregate membership. The supervised pool also bounds
  how many world handles can remain alive while inventory reads are pending.
  """

  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Topology.AtlasLevel
  alias ServiceRadarWebNG.Topology.GodViewStream
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.WorldCache

  require Ash.Query

  @tasks ServiceRadarWebNG.Topology.WorldDetailTasks
  @guards ServiceRadarWebNG.Topology.WorldDetailGuards
  @timeout 10_000
  @max_bytes 262_144
  @max_bundle_metadata_relations 4
  @max_interface_metadata_rows 32

  def fetch(scope, params), do: dispatch(:metadata, scope, params)

  @doc "Selects and enriches one bounded ELK scene for the schema-3 encoder."
  def scene(scope, params), do: dispatch(:scene, scope, params)

  @doc "Validates the same selector and cursor as the encoded scene before overlay admission."
  def traffic_request(params) do
    with {:ok, parsed} <- request(:scene, params),
         do: {:ok, Map.put(parsed, :level_id, scene_id(parsed))}
  end

  @doc "Reads the immutable page in a supervised overlay task. No inventory attributes are returned."
  def traffic_page(request, cache) do
    with {:ok, %{world: world, manifest: manifest}} <- WorldCache.world(cache),
         :ok <- matches_publication(request, manifest),
         {:ok, page} <- scene_page(world, request, :background, cache) do
      {:ok, level(page, request), page.relations}
    end
  end

  @doc "Binds overlay rows to this page in Arrow order, independently of inventory label and health updates."
  def traffic_revision(level) do
    rows = Enum.map(level.edges, &{&1.id, &1.source, &1.target, &1.stale})

    {level.layout_version, level.generation, level.level_id, rows}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp dispatch(mode, scope, params) do
    with {:ok, request} <- request(mode, params) do
      owner = self()
      token = make_ref()

      case Task.Supervisor.start_child(@guards, fn ->
             guard(owner, token, mode, scope, request)
           end) do
        {:ok, pid} -> await(pid, token)
        {:error, :max_children} -> {:error, :busy}
        {:error, _reason} -> {:error, :unavailable}
      end
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp await(pid, token) do
    ref = Process.monitor(pid)

    receive do
      {^token, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        {:error, :unavailable}
    after
      @timeout + 1_000 ->
        # The guard owns cancellation even if this HTTP process disappears.
        Process.demonitor(ref, [:flush])
        {:error, :unavailable}
    end
  end

  defp guard(owner, token, mode, scope, request) do
    Process.flag(:trap_exit, true)
    owner_ref = Process.monitor(owner)
    timer = Process.send_after(self(), {:deadline, token}, @timeout)
    guard = self()

    result =
      case Task.Supervisor.start_child(@tasks, fn ->
             # Linking from the reader closes the spawn/link race if its guard
             # exits unexpectedly before this task starts.
             Process.link(guard)
             send(guard, {token, read(mode, scope, request)})
           end) do
        {:ok, reader} ->
          ref = Process.monitor(reader)
          await_read(reader, ref, owner_ref, token, {:error, :unavailable})

        {:error, :max_children} ->
          {:error, :busy}

        {:error, _reason} ->
          {:error, :unavailable}
      end

    Process.cancel_timer(timer)
    Process.demonitor(owner_ref, [:flush])
    send(owner, {token, result})
  end

  defp await_read(reader, ref, owner_ref, token, result) do
    receive do
      {^token, reply} ->
        await_read(reader, ref, owner_ref, token, reply)

      {:DOWN, ^ref, :process, ^reader, _reason} ->
        result

      {:DOWN, ^owner_ref, :process, _owner, _reason} ->
        cancel_read(reader, ref)

      {:deadline, ^token} ->
        cancel_read(reader, ref)

      {:EXIT, ^reader, _reason} ->
        await_read(reader, ref, owner_ref, token, result)
    end
  end

  defp cancel_read(reader, ref) do
    Process.exit(reader, :kill)

    # Keep admission until the supervised reader really exits. Native work
    # additionally retains its process-wide RAII permit through completion.
    receive do
      {:DOWN, ^ref, :process, ^reader, _reason} -> {:error, :unavailable}
    end
  end

  defp request(mode, %{"kind" => kind, "id" => id, "layout_version" => version, "generation" => generation} = params)
       when is_binary(id) and byte_size(id) > 0 do
    with {:ok, json} <- Jason.encode(params),
         true <- byte_size(json) <= @max_bytes,
         true <- allowed_kind?(mode, kind),
         {:ok, version} <- TileKey.layout_version(version),
         {:ok, generation} <- generation(generation),
         {:ok, tile} <- tile_request(kind, params),
         {:ok, cursor} <- cursor(Map.get(params, "cursor"), kind, version, generation) do
      {:ok,
       %{
         kind: kind,
         id: id,
         layout_version: version,
         generation: generation,
         tile: tile,
         cursor: cursor
       }}
    else
      _ -> {:error, :invalid_detail}
    end
  end

  defp request(_mode, _params), do: {:error, :invalid_detail}

  defp allowed_kind?(:metadata, kind), do: kind in ["device", "relation", "aggregate", "bundle"]

  defp allowed_kind?(:scene, kind),
    do: kind in ["neighborhood", "component_members", "aggregate_members", "bundle_members"]

  defp generation(value) when is_integer(value) and value > 0 and value <= 9_007_199_254_740_991, do: {:ok, value}

  defp generation(value) when is_binary(value) and byte_size(value) in 1..16 do
    case Integer.parse(value) do
      {number, ""} ->
        if Integer.to_string(number) == value,
          do: generation(number),
          else: {:error, :invalid_generation}

      _ ->
        {:error, :invalid_generation}
    end
  end

  defp generation(_value), do: {:error, :invalid_generation}

  defp tile_request(kind, _params) when kind in ["device", "relation", "neighborhood", "component_members"],
    do: {:ok, nil}

  defp tile_request(kind, %{"tile_revision" => revision} = params)
       when kind in ["aggregate", "aggregate_members", "bundle", "bundle_members"] do
    with {:ok, revision} <- TileKey.content_revision(revision),
         {:ok, key} <- TileKey.parse(params) do
      {:ok, %{key: key, revision: revision}}
    end
  end

  defp tile_request(_kind, _params), do: {:error, :invalid_tile}

  defp cursor(nil, _kind, _version, _generation), do: {:ok, nil}

  defp cursor(encoded, kind, version, generation) when is_binary(encoded) and byte_size(encoded) <= 512 do
    with {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{"layout_version" => ^version, "generation" => ^generation} = values} <-
           Jason.decode(json),
         %{"world_revision" => world, "scope_revision" => scope} <- values,
         {:ok, world} <- TileKey.content_revision(world),
         {:ok, scope} <- TileKey.content_revision(scope),
         {:ok, page} <- cursor_page(kind, values) do
      {:ok, Map.merge(page, %{world_revision: world, scope_revision: scope})}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor(_encoded, _kind, _version, _generation), do: {:error, :invalid_cursor}

  defp cursor_page("bundle_members", %{"offset" => offset}) when is_integer(offset) and offset in 0..4_294_967_295,
    do: {:ok, %{offset: offset}}

  defp cursor_page(kind, %{"node_page" => node, "edge_page" => edge})
       when kind in ["neighborhood", "component_members", "aggregate_members"] and is_integer(node) and
              node in 0..4_294_967_295 and is_integer(edge) and edge in 0..4_294_967_295,
       do: {:ok, %{node_page: node, edge_page: edge}}

  defp cursor_page(_kind, _values), do: {:error, :invalid_cursor}

  defp encode_cursor(nil, _request), do: nil

  defp encode_cursor(cursor, request) do
    cursor
    |> Map.merge(Map.take(request, [:layout_version, :generation]))
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp read(mode, scope, request) do
    with {:ok, %{world: world, manifest: manifest}} <- WorldCache.world(),
         :ok <- matches_publication(request, manifest),
         {:ok, details} <- select(mode, scope, world, request),
         {:ok, current} <- WorldCache.manifest(),
         :ok <- matches_publication(request, current) do
      finish(mode, request, details)
    else
      {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  defp finish(:metadata, request, details) do
    bounded(%{
      layout_version: request.layout_version,
      generation: request.generation,
      kind: request.kind,
      id: request.id,
      details: details
    })
  end

  defp finish(:scene, _request, level), do: {:ok, level}

  defp select(:metadata, scope, world, %{kind: "device", id: id}) do
    with {:ok, position} <- TopologyAtlas.search(world, id),
         {:ok, devices} <- GodViewStream.fetch_devices_for_scope(scope, [id]),
         {:ok, level} <- enrich([position], devices) do
      [node] = level.nodes

      {:ok,
       %{
         device: node,
         world_position: Map.take(position, [:x, :y, :min_zoom]),
         scene: %{kind: "neighborhood", id: id},
         deferred_details: level.deferred_details
       }}
    end
  end

  defp select(:metadata, scope, world, %{kind: "relation", id: id}) do
    with {:ok, selected} <- TopologyAtlas.relation(world, id),
         {:ok, devices} <-
           GodViewStream.fetch_devices_for_scope(
             scope,
             Enum.uniq(Enum.map(selected.nodes, & &1.device_id))
           ),
         {:ok, level} <- enrich(selected.nodes, devices) do
      relation =
        selected.relation
        |> Map.delete(:active)
        |> enrich_relation_interface_metadata(scope)

      {:ok,
       %{
         relation: relation,
         endpoints: level.nodes,
         scene: %{kind: "neighborhood", id: selected.relation.source_id},
         deferred_details: level.deferred_details
       }}
    end
  end

  defp select(:metadata, _scope, world, %{kind: "aggregate", id: id, tile: expected} = request) do
    with {:ok, aggregate} <- aggregate(world, request),
         {:ok, info} <- TopologyAtlas.aggregate_info(aggregate) do
      {:ok,
       %{
         members: info.member_count,
         tile_revision: expected.revision,
         scene: %{
           kind: "aggregate_members",
           id: id,
           z: expected.key.z,
           x: expected.key.x,
           y: expected.key.y,
           tile_revision: expected.revision
         }
       }}
    end
  end

  defp select(:metadata, scope, world, %{kind: "bundle", id: id, tile: expected} = request) do
    with {:ok, selection} <- tile_selection(request),
         {:ok, info} <- TopologyAtlas.bundle_info(world, selection, id) do
      relations = bundle_relation_summaries(scope, world, selection, id)

      {:ok,
       %{
         bundle: Map.put(info, :relations, relations),
         tile_revision: expected.revision,
         scene: %{
           kind: "bundle_members",
           id: id,
           z: expected.key.z,
           x: expected.key.x,
           y: expected.key.y,
           tile_revision: expected.revision
         }
       }}
    end
  end

  defp select(:scene, scope, world, request) do
    with {:ok, page} <- scene_page(world, request, :foreground, WorldCache),
         {:ok, devices} <-
           GodViewStream.fetch_devices_for_scope(scope, Enum.map(page.nodes, & &1.device_id)) do
      page |> level(request) |> AtlasLevel.enrich(Map.new(devices, &{&1.uid, &1}))
    end
  end

  defp scene_page(world, %{kind: "bundle_members"} = request, priority, cache) do
    with {:ok, selection} <- tile_selection(request, priority, cache) do
      TopologyAtlas.bundle_detail(world, selection, request.id, request.cursor)
    end
  end

  defp scene_page(world, request, priority, cache) do
    with {:ok, native_scope} <- scene_scope(world, request, priority, cache),
         do: TopologyAtlas.detail(world, native_scope, request.cursor)
  end

  defp scene_scope(_world, %{kind: "neighborhood", id: id}, _priority, _cache), do: {:ok, {:neighborhood, id}}

  defp scene_scope(_world, %{kind: "component_members", id: id}, _priority, _cache), do: {:ok, {:component_members, id}}

  defp scene_scope(world, %{kind: "aggregate_members"} = request, priority, cache) do
    with {:ok, selection} <- aggregate(world, request, priority, cache),
         do: {:ok, {:aggregate_members, selection}}
  end

  defp aggregate(world, %{id: id} = request, priority \\ :foreground, cache \\ WorldCache) do
    with {:ok, selection} <- tile_selection(request, priority, cache),
         do: TopologyAtlas.aggregate_selection(world, selection, id)
  end

  defp tile_selection(%{tile: expected, generation: generation}, priority \\ :foreground, cache \\ WorldCache) do
    with {:ok, tile} <- WorldCache.fetch(expected.key, priority, cache),
         true <- tile.generation == generation and tile.revision == expected.revision do
      {:ok, tile.selection}
    else
      false -> {:error, :stale_revision}
      {:error, _reason} = error -> error
    end
  end

  defp level(page, request) do
    nodes = Enum.map(page.nodes, &%{id: &1.device_id, label: &1.label, aggregate: false})
    edges = AtlasLevel.page_edges(page)

    %{
      level_id: scene_id(request),
      parent_level_id: if(request.cursor, do: scene_id(%{request | cursor: nil})),
      layout_version: request.layout_version,
      generation: request.generation,
      canonical_revision: request.generation,
      structure_revision: {Enum.map(nodes, & &1.id), edges},
      kind: request.kind,
      nodes: nodes,
      edges: edges,
      next_cursor: encode_cursor(page.next_cursor, request),
      counts:
        Map.merge(scene_counts(page), %{
          visible_nodes: length(nodes),
          visible_relations: length(page.relations)
        }),
      budgets: scene_budgets(request.kind)
    }
  end

  defp scene_counts(%{total_relations: total, candidates: candidates}),
    do: %{total_relations: total, scanned_candidates: candidates}

  defp scene_counts(page),
    do: %{
      members: page.total_members,
      selected_relations: page.selected_relations,
      incident_relations: page.incident_relations
    }

  defp scene_budgets("bundle_members"), do: %{nodes: 128, edges: 256, candidates: 4096}

  defp scene_budgets(kind), do: %{nodes: 128, edges: 256, members: if(kind == "neighborhood", do: 127, else: 64)}

  defp scene_id(request) do
    digest =
      {request.layout_version, request.kind, request.id, request.tile, request.cursor}
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    "world-detail:" <> digest
  end

  defp bundle_relation_summaries(scope, world, selection, id) do
    case TopologyAtlas.bundle_detail(world, selection, id, nil) do
      {:ok, %{relations: relations}} when is_list(relations) and relations != [] ->
        sample = Enum.take(relations, @max_bundle_metadata_relations)

        metadata =
          fetch_interface_metadata(scope, Enum.flat_map(sample, &detail_relation_endpoints/1))

        Enum.map(sample, &summarize_bundle_relation(&1, metadata))

      _ ->
        []
    end
  end

  defp enrich_relation_interface_metadata(relation, scope) when is_map(relation) do
    metadata = fetch_interface_metadata(scope, relation_endpoints(relation))

    source_meta =
      lookup_interface_metadata(
        metadata,
        relation.source_id,
        relation.source_if_index,
        relation.source_if_name
      )

    target_meta =
      lookup_interface_metadata(
        metadata,
        relation.target_id,
        relation.target_if_index,
        relation.target_if_name
      )

    source_speed = source_meta && source_meta.speed_bps
    target_speed = target_meta && target_meta.speed_bps

    relation
    |> Map.put(
      :source_if_name,
      nonempty_string(relation.source_if_name) || (source_meta && source_meta.if_name)
    )
    |> Map.put(
      :target_if_name,
      nonempty_string(relation.target_if_name) || (target_meta && target_meta.if_name)
    )
    |> Map.put(:source_speed_bps, source_speed)
    |> Map.put(:target_speed_bps, target_speed)
    |> Map.put(:speed_bps, effective_speed(source_speed, target_speed))
  end

  defp summarize_bundle_relation(rel, metadata) do
    traffic = Map.get(rel, :traffic) || %{}
    source_id = Map.get(traffic, :source_id)
    target_id = Map.get(traffic, :target_id)
    source_if_index = Map.get(traffic, :source_if_index)
    target_if_index = Map.get(traffic, :target_if_index)
    source_if_name = nonempty_string(Map.get(traffic, :source_if_name))
    target_if_name = nonempty_string(Map.get(traffic, :target_if_name))
    source_meta = lookup_interface_metadata(metadata, source_id, source_if_index, source_if_name)
    target_meta = lookup_interface_metadata(metadata, target_id, target_if_index, target_if_name)
    source_speed = source_meta && source_meta.speed_bps
    target_speed = target_meta && target_meta.speed_bps

    %{
      id: rel.id,
      topology_class: Map.get(rel, :topology_class),
      kind: Map.get(traffic, :kind),
      evidence_class: Map.get(rel, :evidence_class),
      role: Map.get(rel, :role),
      source_id: source_id,
      target_id: target_id,
      source_if_name: source_if_name || (source_meta && source_meta.if_name),
      source_if_index: source_if_index,
      target_if_name: target_if_name || (target_meta && target_meta.if_name),
      target_if_index: target_if_index,
      source_speed_bps: source_speed,
      target_speed_bps: target_speed,
      speed_bps: effective_speed(source_speed, target_speed),
      stale: Map.get(rel, :stale, false),
      last_seen: Map.get(rel, :last_seen)
    }
  end

  defp detail_relation_endpoints(%{traffic: traffic}) when is_map(traffic), do: relation_endpoints(traffic)

  defp detail_relation_endpoints(_rel), do: []

  defp relation_endpoints(rel) do
    Enum.filter(
      [
        {Map.get(rel, :source_id), Map.get(rel, :source_if_index), nonempty_string(Map.get(rel, :source_if_name))},
        {Map.get(rel, :target_id), Map.get(rel, :target_if_index), nonempty_string(Map.get(rel, :target_if_name))}
      ],
      fn {device_id, if_index, if_name} ->
        is_binary(device_id) and device_id != "" and (positive_int?(if_index) or is_binary(if_name))
      end
    )
  end

  defp fetch_interface_metadata(nil, _endpoints), do: {%{}, %{}}
  defp fetch_interface_metadata(_scope, []), do: {%{}, %{}}

  defp fetch_interface_metadata(scope, endpoints) do
    device_ids = endpoints |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    if_indices =
      endpoints |> Enum.map(&elem(&1, 1)) |> Enum.filter(&positive_int?/1) |> Enum.uniq()

    if_names = endpoints |> Enum.map(&elem(&1, 2)) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if device_ids == [] or (if_indices == [] and if_names == []) do
      {%{}, %{}}
    else
      query =
        Interface
        |> Ash.Query.for_read(:read, %{}, scope: scope)
        |> filter_interfaces(device_ids, if_indices, if_names)
        |> Ash.Query.sort(timestamp: :desc)
        |> Ash.Query.select([:device_id, :if_index, :if_name, :speed_bps, :if_speed, :timestamp])
        |> Ash.Query.limit(@max_interface_metadata_rows)

      case Ash.read(query, scope: scope) do
        {:ok, page} ->
          rows = if is_struct(page, Ash.Page.Keyset), do: page.results, else: page
          index_interface_metadata(rows)

        _ ->
          {%{}, %{}}
      end
    end
  rescue
    _ -> {%{}, %{}}
  end

  defp filter_interfaces(query, device_ids, if_indices, if_names) when if_indices != [] and if_names != [] do
    Ash.Query.filter(
      query,
      device_id in ^device_ids and (if_index in ^if_indices or if_name in ^if_names)
    )
  end

  defp filter_interfaces(query, device_ids, if_indices, []) do
    Ash.Query.filter(query, device_id in ^device_ids and if_index in ^if_indices)
  end

  defp filter_interfaces(query, device_ids, [], if_names) do
    Ash.Query.filter(query, device_id in ^device_ids and if_name in ^if_names)
  end

  defp index_interface_metadata(rows) do
    Enum.reduce(rows, {%{}, %{}}, fn iface, {by_index, by_name} ->
      entry = %{
        speed_bps: positive_speed(iface.speed_bps) || positive_speed(iface.if_speed),
        if_name: nonempty_string(iface.if_name)
      }

      by_index =
        if positive_int?(iface.if_index) do
          Map.update(
            by_index,
            {iface.device_id, iface.if_index},
            entry,
            &merge_interface_entry(&1, entry)
          )
        else
          by_index
        end

      by_name =
        if is_binary(entry.if_name) do
          Map.update(
            by_name,
            {iface.device_id, entry.if_name},
            entry,
            &merge_interface_entry(&1, entry)
          )
        else
          by_name
        end

      {by_index, by_name}
    end)
  end

  defp merge_interface_entry(existing, incoming) do
    %{
      speed_bps: existing.speed_bps || incoming.speed_bps,
      if_name: existing.if_name || incoming.if_name
    }
  end

  defp lookup_interface_metadata({by_index, by_name}, device_id, if_index, if_name) when is_binary(device_id) do
    index_hit = if positive_int?(if_index), do: Map.get(by_index, {device_id, if_index})

    name_hit =
      if is_binary(nonempty_string(if_name)),
        do: Map.get(by_name, {device_id, String.trim(if_name)})

    case {index_hit, name_hit} do
      {nil, nil} -> nil
      {hit, nil} -> hit
      {nil, hit} -> hit
      {first, second} -> merge_interface_entry(first, second)
    end
  end

  defp lookup_interface_metadata(_metadata, _device_id, _if_index, _if_name), do: nil

  defp effective_speed(a, b) when is_integer(a) and a > 0 and is_integer(b) and b > 0, do: min(a, b)

  defp effective_speed(a, _b) when is_integer(a) and a > 0, do: a
  defp effective_speed(_a, b) when is_integer(b) and b > 0, do: b
  defp effective_speed(_a, _b), do: nil

  defp positive_speed(value) when is_integer(value) and value > 0, do: value
  defp positive_speed(_value), do: nil

  defp positive_int?(value) when is_integer(value) and value > 0, do: true
  defp positive_int?(_value), do: false

  defp nonempty_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp nonempty_string(_value), do: nil

  defp enrich(positions, devices) do
    level = %{
      nodes: Enum.map(positions, &%{id: &1.device_id, label: &1.label, aggregate: false}),
      structure_revision: Enum.map(positions, & &1.device_id),
      budgets: %{nodes: length(positions), edges: 0}
    }

    AtlasLevel.enrich(level, Map.new(devices, &{&1.uid, &1}))
  end

  defp matches_publication(%{layout_version: version, generation: generation}, %{
         layout_version: version,
         generation: generation
       }), do: :ok

  defp matches_publication(%{layout_version: version}, %{layout_version: version}), do: {:error, :stale_revision}

  defp matches_publication(_request, _manifest), do: {:error, :layout_changed}

  defp bounded(content) do
    payload = Jason.encode!(content)

    if byte_size(payload) <= @max_bytes do
      revision = :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower)
      {:ok, %{content: content, payload: payload, revision: revision}}
    else
      {:error, :payload_too_large}
    end
  end
end
