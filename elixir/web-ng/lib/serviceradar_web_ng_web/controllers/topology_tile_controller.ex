defmodule ServiceRadarWebNGWeb.TopologyTileController do
  use Phoenix.Controller, formats: [:json]

  import Plug.Conn

  alias ServiceRadar.NetworkDiscovery.World
  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNG.Topology.BitmapIndex
  alias ServiceRadarWebNG.Topology.BitmapQueries
  alias ServiceRadarWebNG.Topology.BitmapSelection
  alias ServiceRadarWebNG.Topology.BitmapSource
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldDetails
  alias ServiceRadarWebNG.Topology.WorldOverlay
  alias ServiceRadarWebNG.Topology.WorldScene
  alias ServiceRadarWebNGWeb.FeatureFlags

  plug(:authorize)

  def manifest(conn, _params) do
    with {:ok, _scope} <- current_authority(conn),
         {:ok, manifest} <- WorldCache.manifest(),
         payload = manifest_payload(manifest),
         {:ok, _scope} <- current_authority(conn) do
      conn
      |> generation_headers(manifest)
      |> json(payload)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def show(conn, params) do
    with {:ok, _scope} <- current_authority(conn),
         {:ok, key} <- TileKey.parse(params),
         {:ok, tile} <- WorldCache.fetch(key),
         {:ok, _scope} <- current_authority(conn) do
      etag = ~s("#{key.layout_version}:#{tile.revision}")
      transform = TileKey.transform(key)

      conn =
        conn
        |> generation_headers(%{layout_version: key.layout_version, generation: tile.generation})
        |> put_resp_header("x-sr-god-view-schema", "3")
        |> put_resp_header("x-sr-topology-origin-x", Integer.to_string(transform.origin_x))
        |> put_resp_header("x-sr-topology-origin-y", Integer.to_string(transform.origin_y))
        |> put_resp_header("x-sr-topology-scale", Float.to_string(transform.scale))

      conditional_payload(conn, tile.payload, etag, "application/vnd.apache.arrow.file")
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def search(conn, %{"device_id" => id} = params) when is_binary(id) and byte_size(id) > 0 do
    with {:ok, scope} <- current_authority(conn),
         {:ok, %{world: world, manifest: manifest}} <- WorldCache.world(),
         {:ok, position} <- TopologyAtlas.search(world, id),
         {:ok, %{} = _position} <- World.lookup_device(scope, manifest.layout_version, id),
         :ok <- BitmapSelection.authorize(scope, params, [id]),
         {:ok, _scope} <- current_authority(conn) do
      conn
      |> generation_headers(manifest)
      |> json(%{
        layout_version: manifest.layout_version,
        generation: manifest.generation,
        device_id: position.device_id,
        x: position.x,
        y: position.y,
        zoom: position.min_zoom
      })
    else
      {:ok, nil} -> error(conn, :not_found)
      {:error, reason} -> error(conn, reason)
    end
  end

  def search(conn, _params), do: error(conn, :invalid_search)

  def details(conn, params) do
    with {:ok, scope} <- current_authority(conn),
         {:ok, result} <- WorldDetails.fetch(scope, params),
         :ok <- BitmapSelection.details(scope, params, result.content),
         {:ok, _scope} <- current_authority(conn) do
      json_payload(conn, result.content, result.payload, result.revision)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def scene(conn, %{"traffic_revision" => revision} = params) do
    with :ok <- BitmapSelection.unfiltered_only(params),
         {:ok, _scope} <- current_authority(conn),
         {:ok, revision} <- TileKey.content_revision(revision),
         {:ok, content} <- WorldOverlay.fetch_scene(params, revision),
         {:ok, _scope} <- current_authority(conn) do
      digest = :sha256 |> :crypto.hash(content.json) |> Base.encode16(case: :lower)

      conn
      |> put_resp_header("x-sr-topology-server-time", Integer.to_string(System.system_time(:millisecond)))
      |> json_payload(content, content.json, "traffic:" <> digest)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def scene(conn, params) do
    with :ok <- BitmapSelection.unfiltered_only(params),
         {:ok, scope} <- current_authority(conn),
         {:ok, level} <- WorldDetails.scene(scope, params),
         {:ok, encoded} <- WorldScene.encode(level),
         {:ok, _scope} <- current_authority(conn) do
      etag = ~s("#{level.layout_version}:#{encoded.revision}")

      conn =
        conn
        |> generation_headers(level)
        |> put_resp_header("x-sr-god-view-schema", "3")
        |> put_resp_header("x-sr-god-view-revision", Integer.to_string(level.revision))
        |> put_resp_header("x-sr-god-view-generated-at", DateTime.to_iso8601(DateTime.utc_now()))
        |> put_resp_header("x-sr-topology-level-id", level.level_id)
        |> put_resp_header("x-sr-topology-traffic-revision", WorldDetails.traffic_revision(level))
        |> put_resp_header("x-sr-topology-next-cursor", level.next_cursor || "")

      conditional_payload(conn, encoded.payload, etag, "application/vnd.apache.arrow.file")
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def overlay(conn, %{"revision" => revision} = params) do
    with {:ok, _scope} <- current_authority(conn),
         {:ok, key} <- TileKey.parse(params),
         {:ok, revision} <- TileKey.content_revision(revision),
         {:ok, content} <- WorldOverlay.fetch(key, revision),
         {:ok, payload, content_type} <- overlay_payload(conn, content),
         :ok <- overlay_budget(payload),
         {:ok, _scope} <- current_authority(conn) do
      digest = :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower)

      conn
      |> generation_headers(content)
      |> conditional_payload(payload, ~s("#{content.layout_version}:overlay:#{digest}"), content_type)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def overlay(conn, _params), do: error(conn, :invalid_tile)

  defp manifest_payload(manifest) do
    manifest
    |> Map.take([
      :layout_version,
      :generation,
      :extent,
      :bounds,
      :algorithm_version,
      :zmax,
      :node_count,
      :relation_count,
      :pipeline_stats,
      :generated_at,
      :observed_generation,
      :catching_up
    ])
    |> Map.merge(overlay_protocols(manifest))
  end

  defp overlay_protocols(manifest) do
    if BitmapQueries.enabled?(),
      do: %{
        bitmap_membership_protocol: 1,
        bitmap_membership_protocols: [1, 2],
        world_overlay_protocol: 1,
        bitmap: bitmap_descriptor(manifest)
      },
      else: %{}
  end

  defp bitmap_descriptor(manifest) do
    case BitmapSource.query_descriptor() do
      {:ok, query} -> Map.put(bitmap_readiness(manifest), :query, query)
      {:error, _reason} -> %{ready: false, reason: "invalid_filter_configuration"}
    end
  end

  defp bitmap_readiness(manifest) do
    with {:ok, snapshot} <- BitmapIndex.snapshot(),
         {:ok, %{manifest: current, ordinals: %{info: info} = projection}} <- WorldCache.world(),
         true <- current.generation == manifest.generation and info.dictionary_epoch == snapshot.dictionary_epoch do
      %{
        ready: true,
        progress: snapshot.progress,
        projection: Map.put(Map.take(info, [:mapped, :total]), :completed_at, projection.completed_at)
      }
    else
      {:error, reason} when is_atom(reason) -> %{ready: false, reason: Atom.to_string(reason)}
      _ -> %{ready: false, reason: "membership_not_ready"}
    end
  end

  defp overlay_payload(conn, %{binary: payload}) do
    if BitmapQueries.enabled?() and accepts_overlay?(conn),
      do: {:ok, payload, "application/vnd.serviceradar.world-overlay"},
      else: {:error, :overlay_protocol_changed}
  end

  defp accepts_overlay?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.any?(fn value ->
      value
      |> String.split(";", parts: 2)
      |> List.first()
      |> String.trim()
      |> String.downcase() == "application/vnd.serviceradar.world-overlay"
    end)
  end

  defp overlay_budget(payload) when byte_size(payload) <= 262_144, do: :ok
  defp overlay_budget(_payload), do: {:error, :payload_too_large}

  defp json_payload(conn, content, payload, revision) do
    etag = ~s("#{content.layout_version}:#{revision}")

    conn
    |> generation_headers(content)
    |> conditional_payload(payload, etag, "application/json")
  end

  # The content type is one of three constants and the payload is a tile this
  # server built.
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  defp conditional_payload(conn, payload, etag, content_type) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-cache")
      |> put_resp_header("etag", etag)

    if matches_etag?(conn, etag),
      do: send_resp(conn, :not_modified, ""),
      else: conn |> put_resp_content_type(content_type) |> send_resp(:ok, payload)
  end

  def relayout(conn, _params) do
    with {:ok, scope} <- authorize_relayout(conn.assigns.current_scope),
         {:ok, operation} <- World.request_relayout(scope) do
      conn |> put_status(:accepted) |> json(operation)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  defp authorize_relayout(scope) do
    case RBAC.authorize_current(scope, ["settings.networks.manage"]) do
      {:ok, current_scope} -> {:ok, current_scope}
      {:error, _reason} -> {:error, :forbidden}
    end
  end

  defp authorize(conn, _opts) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case current_authority(conn) do
      {:ok, current_scope} -> assign(conn, :current_scope, current_scope)
      {:error, reason} -> conn |> error(reason) |> halt()
    end
  end

  defp current_authority(conn) do
    with true <- FeatureFlags.god_view_enabled?(),
         %Scope{user: user} = scope when not is_nil(user) <- conn.assigns[:current_scope],
         {:ok, current_scope} <- RBAC.authorize_current(scope, ["analytics.view", "devices.view"]) do
      {:ok, current_scope}
    else
      false -> {:error, :god_view_disabled}
      {:error, _reason} -> {:error, :forbidden}
      _ -> {:error, :unauthorized}
    end
  end

  defp generation_headers(conn, manifest) do
    conn
    |> put_resp_header("x-sr-topology-layout-version", manifest.layout_version)
    |> put_resp_header("x-sr-topology-generation", Integer.to_string(manifest.generation))
  end

  defp matches_etag?(conn, expected) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.any?(fn value -> String.trim(value) in ["*", expected, "W/" <> expected] end)
  end

  defp error(conn, reason) do
    {status, code} =
      case BitmapQueries.http_status(reason) do
        {status, code} -> {status, code}
        nil -> tile_status(reason)
      end

    conn = if status == 503, do: put_resp_header(conn, "retry-after", "1"), else: conn
    conn |> put_resp_header("cache-control", "no-store") |> put_status(status) |> json(%{error: code})
  end

  defp tile_status(reason) do
    case reason do
      :god_view_disabled ->
        {404, "god_view_disabled"}

      :invalid_tile ->
        {400, "invalid_tile"}

      :invalid_revision ->
        {400, "invalid_revision"}

      :invalid_search ->
        {400, "invalid_search"}

      :invalid_detail ->
        {400, "invalid_detail"}

      :filtered_detail_unavailable ->
        {422, "filtered_detail_unavailable"}

      :stale_revision ->
        {409, "stale_revision"}

      :overlay_protocol_changed ->
        {409, "overlay_protocol_changed"}

      reason when reason in [:payload_too_large, :overlay_budget_exceeded, :tile_budget_exceeded] ->
        {413, "topology_budget_exceeded"}

      :not_found ->
        {404, "topology_item_not_found"}

      :layout_changed ->
        {409, "layout_changed"}

      :busy ->
        {503, "tile_busy"}

      :not_ready ->
        {503, "world_not_ready"}

      _ ->
        {503, "world_unavailable"}
    end
  end
end
