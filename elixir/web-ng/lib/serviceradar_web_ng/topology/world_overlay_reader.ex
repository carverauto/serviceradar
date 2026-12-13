defmodule ServiceRadarWebNG.Topology.WorldOverlayReader do
  @moduledoc "Two-stage topology telemetry reads that release native worlds before waiting for telemetry SQL."

  alias ServiceRadar.Observability.SRQLRunner
  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Topology.TileControl
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldDetails
  alias ServiceRadarWebNG.Topology.WorldFlow
  alias ServiceRadarWebNG.Topology.WorldHealth
  alias ServiceRadarWebNG.Topology.WorldOverlayFrame

  @max_prepared_bytes 8_388_608

  @doc "Returns only plain bounded data; the caller must end this task before starting read_rates/2."
  def prepare(%{level_id: _} = request, expected, revision, _continuation, cache, _health_owner) do
    with {:ok, level, relations} <- WorldDetails.traffic_page(request, cache),
         true <- TileControl.fence(level) == expected and WorldDetails.traffic_revision(level) == revision do
      prepare_scene(level, relations, revision)
    else
      false -> {:error, :stale_revision}
      error -> error
    end
  end

  def prepare(key, expected, revision, continuation, cache, health_owner) do
    with {:ok, tile} <- WorldCache.fetch(key, :background, cache),
         true <- tile.revision == revision,
         {:ok, %{world: world, health: health, manifest: manifest, progress: progress}} <-
           WorldHealth.snapshot(health_owner),
         true <- TileControl.fence(manifest) == expected and tile.generation == expected.generation,
         %{selection: selection, flow_edges: edges} when is_list(edges) and length(edges) <= 512 <- tile,
         {:ok, health} <- TopologyAtlas.tile_health(world, health, selection),
         cursor = if(continuation && continuation.revision == tile.revision, do: continuation.cursor),
         {:ok, page} <- TopologyAtlas.tile_relations(world, selection, cursor, 256),
         :ok <- validate_page(edges, page),
         {:ok, current} <- WorldCache.manifest(cache),
         true <- TileControl.fence(current) == expected do
      prepared = %{
        key: key,
        fence: expected,
        revision: tile.revision,
        edges: edges,
        page: exclude_stale_telemetry(page, edges),
        health: health |> Map.put(:source, source_progress(progress)) |> Map.put(:sampled_at, DateTime.utc_now())
      }

      bounded(prepared)
    else
      false -> {:error, :source_changed}
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_tile_receipt}
    end
  end

  @doc "Builds a plain single-relation receipt in the same order as the bounded scene."
  def prepare_scene(level, relations, revision) when length(relations) <= 256 do
    edges = Enum.map(level.edges, &%{id: &1.id, stale: &1.stale, count: 1})

    page = %{
      relations: Enum.map(relations, & &1.traffic),
      total_rendered_relations: length(edges),
      candidates: length(relations),
      next_cursor: nil
    }

    with :ok <- validate_page(edges, page),
         true <- Enum.map(edges, & &1.id) == Enum.map(page.relations, & &1.relation_id) do
      prepared = %{
        fence: TileControl.fence(level),
        level_id: level.level_id,
        revision: revision,
        edges: edges,
        page: exclude_stale_telemetry(page, edges)
      }

      bounded(prepared)
    else
      false -> {:error, :invalid_tile_receipt}
      error -> error
    end
  end

  def prepare_scene(_, _, _), do: {:error, :overlay_budget_exceeded}

  @doc "Reads backend-routed telemetry without retaining a native world or selection resource."
  def read_rates(prepared, settings) do
    request = WorldFlow.request(prepared.page.relations, DateTime.utc_now(), settings)

    with {:ok, rows} <- rates(request) do
      flow = WorldFlow.summarize(prepared.edges, prepared.page, rows, request)
      encode_rates(prepared, flow, request.until)
    end
  end

  # The immutable detail page binds row ordinals to canonical identities.
  # Only the directional measurements leave the server.
  defp encode_rates(%{level_id: level_id} = prepared, flow, sampled_at) do
    content =
      Map.merge(prepared.fence, %{
        level_id: level_id,
        revision: prepared.revision,
        sampled_at: sampled_at,
        rates:
          Enum.map(flow.edges, fn edge ->
            [
              edge.forward.observed_packets_per_second,
              edge.reverse.observed_packets_per_second,
              edge.forward.observed_octets_per_second,
              edge.reverse.observed_octets_per_second
            ]
          end)
      })

    encoded = Jason.encode!(content)

    if byte_size(encoded) <= 262_144 do
      payload = Map.put(prepared.fence, :json, encoded)
      {:ok, %{payload: payload, continuation: nil}}
    else
      {:error, :overlay_budget_exceeded}
    end
  end

  defp encode_rates(prepared, flow, sampled_at) do
    payload = %{
      layout_version: prepared.fence.layout_version,
      generation: prepared.fence.generation,
      tile_id: TileKey.id(prepared.key),
      revision: prepared.revision,
      health: prepared.health,
      flow: flow,
      sampled_at: sampled_at
    }

    with {:ok, content} <- encode_payload(payload) do
      {:ok, %{payload: content, continuation: %{revision: prepared.revision, cursor: prepared.page.next_cursor}}}
    end
  end

  defp encode_payload(payload) do
    case WorldOverlayFrame.encode(payload) do
      {:ok, frame} -> {:ok, payload |> Map.take([:layout_version, :generation]) |> Map.put(:binary, frame)}
      {:error, :frame_budget} -> {:error, :overlay_budget_exceeded}
      error -> error
    end
  end

  defp bounded(prepared) do
    if :erlang.external_size(prepared) <= @max_prepared_bytes,
      do: {:ok, prepared},
      else: {:error, :overlay_budget_exceeded}
  end

  defp rates(%{pairs: []}), do: {:ok, []}

  defp rates(request) do
    SRQLRunner.interface_rates(request.pairs, request.since, request.until,
      fresh_after: request.fresh_after,
      timeout: request.timeout_ms
    )
  end

  defp source_progress(progress) do
    Map.take(progress, [:source_status, :observed, :total, :last_read_at, :reconciled_since, :pending, :reconciling])
  end

  defp validate_page(edges, page) do
    ids = MapSet.new(Enum.map(edges, & &1.id))
    counts = Map.new(edges, &{&1.id, &1.count})
    selected = Enum.frequencies_by(page.relations, & &1.rendered_edge_id)

    valid =
      length(page.relations) <= 256 and page.candidates <= 4096 and
        Enum.all?(edges, &(is_binary(&1.id) and is_integer(&1.count) and &1.count > 0)) and
        MapSet.size(ids) == length(edges) and
        Enum.sum(Enum.map(edges, & &1.count)) == page.total_rendered_relations and
        length(Enum.uniq_by(page.relations, & &1.relation_id)) == length(page.relations) and
        Enum.all?(selected, fn {id, count} -> MapSet.member?(ids, id) and count <= counts[id] end) and
        Enum.all?(page.relations, &(counts[&1.rendered_edge_id] == &1.bundle_members))

    if valid, do: :ok, else: {:error, :invalid_tile_receipt}
  end

  defp exclude_stale_telemetry(page, edges) do
    stale_ids = edges |> Enum.filter(&(Map.get(&1, :stale) == true)) |> MapSet.new(& &1.id)

    Map.update!(page, :relations, fn relations ->
      Enum.map(relations, fn relation ->
        if MapSet.member?(stale_ids, relation.rendered_edge_id),
          do: Map.put(relation, :telemetry_eligible, false),
          else: relation
      end)
    end)
  end
end
