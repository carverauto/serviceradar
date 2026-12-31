defmodule ServiceRadar.NetworkDiscovery.TopologyReplay do
  @moduledoc """
  Domain service for recording and querying bounded historical topology and
  directional link utilization replay snapshots.

  Snapshots store compact node health summaries and directional edge throughput,
  utilization, error, and discard rates in `platform.topology_replay_snapshots`.
  Retention pruning is always bounded so replay maintenance never blocks live
  God View snapshot publication.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.NetworkDiscovery.TopologyReplaySnapshot
  alias ServiceRadar.Repo

  require Logger

  @snapshot_version 1
  @default_max_nodes 500
  @default_max_edges 2_000
  @default_capture_interval_ms 300_000
  @default_retention_hours 168
  @default_prune_limit 500
  @max_prune_limit 1_000
  @default_range_hours 24
  @max_range_days 30
  @max_range_seconds @max_range_days * 86_400
  @default_limit 120
  @max_limit 240
  @read_permissions ["devices.view", "settings.networks.manage"]
  @throttle_key {__MODULE__, :last_capture_ms}

  @type range_params :: %{
          start_at: DateTime.t(),
          end_at: DateTime.t(),
          limit: pos_integer()
        }

  @doc """
  Normalizes and compacts node health summaries and directional link telemetry
  into a bounded snapshot payload suitable for persistence or replay export.
  """
  @spec build_snapshot_payload([map()], [map()], keyword()) :: map()
  def build_snapshot_payload(nodes, edges, opts \\ []) when is_list(nodes) and is_list(edges) do
    captured_at = normalize_captured_at(Keyword.get(opts, :captured_at))
    snapshot_version = positive_int(Keyword.get(opts, :snapshot_version), @snapshot_version)
    max_nodes = positive_int(Keyword.get(opts, :max_nodes), @default_max_nodes)
    max_edges = positive_int(Keyword.get(opts, :max_edges), @default_max_edges)

    compact_nodes =
      nodes
      |> Enum.reduce(%{}, fn raw, acc ->
        case normalize_node(raw) do
          %{"uid" => uid} = node -> Map.put_new(acc, uid, node)
          nil -> acc
        end
      end)
      |> Map.values()
      |> Enum.sort_by(& &1["uid"])
      |> Enum.take(max_nodes)

    compact_edges =
      edges
      |> Enum.map(&normalize_edge/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort_by(fn edge ->
        {edge["source_uid"], edge["target_uid"], edge["source_if"] || "", edge["target_if"] || ""}
      end)
      |> Enum.uniq_by(fn edge ->
        {edge["source_uid"], edge["target_uid"], edge["source_if"] || "", edge["target_if"] || ""}
      end)
      |> Enum.take(max_edges)

    %{
      captured_at: captured_at,
      snapshot_version: snapshot_version,
      node_count: length(compact_nodes),
      edge_count: length(compact_edges),
      nodes: compact_nodes,
      edges: compact_edges
    }
  end

  @doc """
  Dispatches a non-blocking, interval-throttled replay snapshot write under a
  `Task.Supervisor` so live topology publication is never blocked by database
  writes or retention pruning.
  """
  @spec maybe_record_snapshot_async([map()], [map()], keyword()) ::
          {:ok, pid()} | :throttled | :disabled | :skipped | {:error, term()}
  def maybe_record_snapshot_async(nodes, edges, opts \\ [])
      when is_list(nodes) and is_list(edges) do
    enabled? =
      Keyword.get_lazy(opts, :enabled, fn ->
        Application.get_env(:serviceradar_core, :topology_replay_capture_enabled, true) == true
      end)

    interval_ms =
      Keyword.get_lazy(opts, :interval_ms, fn ->
        Application.get_env(
          :serviceradar_core,
          :topology_replay_capture_interval_ms,
          @default_capture_interval_ms
        )
      end)

    task_supervisor =
      Keyword.get(opts, :task_supervisor, ServiceRadar.Reload.TaskSupervisor)

    cond do
      not enabled? ->
        :disabled

      nodes == [] and edges == [] ->
        :skipped

      is_nil(Process.whereis(task_supervisor)) ->
        :skipped

      not claim_capture_slot(interval_ms, Keyword.get(opts, :now_ms)) ->
        :throttled

      true ->
        record_opts = Keyword.drop(opts, [:enabled, :interval_ms, :task_supervisor, :now_ms])

        case Task.Supervisor.start_child(task_supervisor, fn ->
               record_snapshot(nodes, edges, record_opts)
             end) do
          {:ok, pid} ->
            {:ok, pid}

          {:error, reason} = error ->
            Logger.warning("Topology replay async capture dispatch failed: #{inspect(reason)}")
            error
        end
    end
  end

  @doc """
  Persists a compact topology replay snapshot and optionally prunes expired
  rows in a bounded batch. Prune errors are logged without failing snapshot
  persistence.
  """
  @spec record_snapshot([map()], [map()], keyword()) ::
          {:ok, TopologyReplaySnapshot.t()} | {:error, term()}
  def record_snapshot(nodes, edges, opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:topology_replay))
    payload = build_snapshot_payload(nodes, edges, opts)

    case TopologyReplaySnapshot
         |> Ash.Changeset.for_create(:create, payload)
         |> Ash.create(actor: actor) do
      {:ok, snapshot} ->
        maybe_prune(payload.captured_at, opts)
        {:ok, snapshot}

      {:error, reason} = error ->
        Logger.warning("Topology replay snapshot write failed: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Deletes up to `limit` snapshots older than `cutoff` in ascending age order.
  """
  @spec delete_snapshots_before(DateTime.t(), pos_integer()) :: non_neg_integer()
  def delete_snapshots_before(%DateTime{} = cutoff, limit \\ @default_prune_limit) do
    bounded_limit = limit |> positive_int(@default_prune_limit) |> min(@max_prune_limit)

    expired_ids =
      from(s in TopologyReplaySnapshot,
        where: s.captured_at < ^cutoff,
        order_by: [asc: s.captured_at, asc: s.id],
        limit: ^bounded_limit,
        select: s.id
      )

    {deleted, _} =
      Repo.delete_all(from(s in TopologyReplaySnapshot, where: s.id in subquery(expired_ids)),
        prefix: "platform"
      )

    deleted
  end

  @doc """
  Parses and validates replay query parameters (`start`, `end`, `limit`).

  Defaults to the trailing 24 hours with a 120-frame limit. Rejects inverted
  ranges, invalid timestamps, ranges longer than 30 days, and non-positive
  limits. Limits above 240 are capped to 240.
  """
  @spec parse_range_params(map(), DateTime.t()) ::
          {:ok, range_params()} | {:error, {:invalid_request, String.t()}}
  def parse_range_params(params, %DateTime{} = now \\ DateTime.utc_now()) when is_map(params) do
    raw_start = map_param(params, :start)
    raw_end = map_param(params, :end)
    raw_limit = map_param(params, :limit)

    with {:ok, parsed_end} <- parse_optional_datetime(raw_end, "end"),
         {:ok, parsed_start} <- parse_optional_datetime(raw_start, "start"),
         {:ok, limit} <- parse_limit(raw_limit) do
      end_at = parsed_end || now
      start_at = parsed_start || DateTime.shift(end_at, hour: -@default_range_hours)

      cond do
        DateTime.after?(start_at, end_at) ->
          {:error, {:invalid_request, "start must be less than or equal to end"}}

        DateTime.diff(end_at, start_at, :second) > @max_range_seconds ->
          {:error, {:invalid_request, "time range must not exceed #{@max_range_days} days"}}

        true ->
          {:ok, %{start_at: start_at, end_at: end_at, limit: limit}}
      end
    end
  end

  @doc """
  Lists ordered historical topology replay frames for an authorized caller.
  """
  @spec list_frames(map() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, :forbidden | {:invalid_request, String.t()} | term()}
  def list_frames(scope, params, opts \\ []) when is_map(params) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- authorize_read(scope),
         {:ok, range} <- parse_range_params(params, now) do
      actor = SystemActor.system(:topology_replay_read)

      TopologyReplaySnapshot
      |> Ash.Query.for_read(:list_range, %{
        start_at: range.start_at,
        end_at: range.end_at,
        limit: range.limit
      })
      |> Ash.read(actor: actor)
      |> case do
        {:ok, snapshots} -> {:ok, format_response(snapshots, range)}
        {:error, _reason} = error -> error
      end
    end
  end

  @doc """
  Formats a compact live topology frame payload from current directional edges.
  """
  @spec format_live_frame([map()], keyword()) :: map()
  def format_live_frame(edges, opts \\ []) when is_list(edges) do
    payload = build_snapshot_payload([], edges, opts)

    %{
      captured_at: DateTime.to_iso8601(payload.captured_at),
      edge_count: payload.edge_count,
      edges: payload.edges
    }
  end

  @doc """
  Formats replay snapshot records and validated window metadata for JSON API
  responses.
  """
  @spec format_response([map()], range_params()) :: map()
  def format_response(snapshots, %{start_at: start_at, end_at: end_at, limit: limit})
      when is_list(snapshots) do
    frames = Enum.map(snapshots, &serialize_frame/1)

    %{
      frames: frames,
      meta: %{
        start: DateTime.to_iso8601(start_at),
        end: DateTime.to_iso8601(end_at),
        count: length(frames),
        limit: limit
      }
    }
  end

  @doc """
  Checks whether the provided scope or actor holds permission to read topology
  replay frames.
  """
  @spec authorize_read(map() | nil) :: :ok | {:error, :forbidden}
  def authorize_read(scope) do
    if authorized_reader?(scope), do: :ok, else: {:error, :forbidden}
  end

  defp authorized_reader?(%{role: :system}), do: true

  defp authorized_reader?(%{permissions: %MapSet{} = permissions}) do
    Enum.any?(@read_permissions, &RBAC.Catalog.holds?(permissions, &1))
  end

  defp authorized_reader?(%{user: %{role: :system}}), do: true

  defp authorized_reader?(%{user: user}) when not is_nil(user) do
    Enum.any?(@read_permissions, &RBAC.has_permission?(user, &1))
  end

  defp authorized_reader?(%{id: _} = user) do
    Enum.any?(@read_permissions, &RBAC.has_permission?(user, &1))
  end

  defp authorized_reader?(_scope), do: false

  defp claim_capture_slot(interval_ms, now_ms_override) do
    now_ms =
      if is_integer(now_ms_override) and now_ms_override > 0 do
        now_ms_override
      else
        System.system_time(:millisecond)
      end

    bounded_interval =
      if is_integer(interval_ms) and interval_ms >= 0,
        do: interval_ms,
        else: @default_capture_interval_ms

    slot = capture_throttle_slot()
    last_ms = :atomics.get(slot, 1)

    if last_ms == 0 or now_ms - last_ms >= bounded_interval do
      :atomics.compare_exchange(slot, 1, last_ms, now_ms) == :ok
    else
      false
    end
  end

  defp capture_throttle_slot do
    case :persistent_term.get(@throttle_key, nil) do
      nil ->
        slot = :atomics.new(1, signed: true)
        :persistent_term.put(@throttle_key, slot)
        slot

      slot ->
        slot
    end
  end

  defp maybe_prune(reference_time, opts) do
    if Keyword.get(opts, :prune, true) do
      default_retention =
        Application.get_env(
          :serviceradar_core,
          :topology_replay_retention_hours,
          @default_retention_hours
        )

      default_prune_limit =
        Application.get_env(
          :serviceradar_core,
          :topology_replay_prune_limit,
          @default_prune_limit
        )

      retention_hours =
        positive_int(
          Keyword.get(opts, :retention_hours, default_retention),
          @default_retention_hours
        )

      prune_limit =
        positive_int(Keyword.get(opts, :prune_limit, default_prune_limit), @default_prune_limit)

      cutoff = DateTime.shift(reference_time, hour: -retention_hours)

      try do
        delete_snapshots_before(cutoff, prune_limit)
      rescue
        error ->
          Logger.warning("Topology replay retention prune failed: #{Exception.message(error)}")
          0
      end
    else
      0
    end
  end

  defp normalize_node(raw) when is_map(raw) do
    uid =
      get_value(raw, :uid) ||
        get_value(raw, :device_uid) ||
        get_value(raw, :id)

    case normalize_string(uid) do
      nil ->
        nil

      normalized_uid ->
        {latitude, longitude} =
          normalize_coordinates(get_value(raw, :latitude), get_value(raw, :longitude))

        %{
          "uid" => normalized_uid,
          "hostname" => normalize_string(get_value(raw, :hostname)),
          "site_code" => normalize_string(get_value(raw, :site_code)),
          "site_name" => normalize_string(get_value(raw, :site_name)),
          "latitude" => latitude,
          "longitude" => longitude,
          "cpu_pct" => round_float(get_value(raw, :cpu_pct), 0.0, 100.0),
          "memory_pct" => round_float(get_value(raw, :memory_pct), 0.0, 100.0),
          "uptime_seconds" => non_neg_int(get_value(raw, :uptime_seconds)),
          "is_available" => normalize_bool(get_value(raw, :is_available)),
          "alert_count" => non_neg_int(get_value(raw, :alert_count)) || 0
        }
    end
  end

  defp normalize_node(_raw), do: nil

  defp normalize_edge(raw) when is_map(raw) do
    source_uid =
      normalize_string(get_value(raw, :source_uid) || get_value(raw, :source))

    target_uid =
      normalize_string(get_value(raw, :target_uid) || get_value(raw, :target))

    if is_nil(source_uid) or is_nil(target_uid) do
      nil
    else
      capacity_bps = non_neg_int(get_value(raw, :capacity_bps) || get_value(raw, :speed_bps))
      rx_bps = non_neg_int(get_value(raw, :rx_bps) || get_value(raw, :in_bps)) || 0
      tx_bps = non_neg_int(get_value(raw, :tx_bps) || get_value(raw, :out_bps)) || 0
      utilization_pct = compute_utilization_pct(capacity_bps, rx_bps, tx_bps)

      errors_per_sec =
        compute_rate(
          get_value(raw, :errors_per_sec),
          get_value(raw, :in_errors_per_sec),
          get_value(raw, :out_errors_per_sec)
        )

      discards_per_sec =
        compute_rate(
          get_value(raw, :discards_per_sec),
          get_value(raw, :in_discards_per_sec),
          get_value(raw, :out_discards_per_sec)
        )

      %{
        "source_uid" => source_uid,
        "target_uid" => target_uid,
        "source_if" => normalize_string(get_value(raw, :source_if)),
        "target_if" => normalize_string(get_value(raw, :target_if)),
        "source_if_uid" => normalize_string(get_value(raw, :source_if_uid)),
        "target_if_uid" => normalize_string(get_value(raw, :target_if_uid)),
        "capacity_bps" => capacity_bps,
        "rx_bps" => rx_bps,
        "tx_bps" => tx_bps,
        "utilization_pct" => utilization_pct,
        "errors_per_sec" => errors_per_sec,
        "discards_per_sec" => discards_per_sec,
        "status" =>
          normalize_edge_status(
            get_value(raw, :status),
            utilization_pct,
            errors_per_sec,
            discards_per_sec
          )
      }
    end
  end

  defp normalize_edge(_raw), do: nil

  defp compute_utilization_pct(capacity_bps, _rx_bps, _tx_bps)
       when is_nil(capacity_bps) or capacity_bps <= 0 do
    0.0
  end

  defp compute_utilization_pct(capacity_bps, rx_bps, tx_bps) do
    peak_bps = max(rx_bps, tx_bps)
    pct = peak_bps / capacity_bps * 100.0
    Float.round(min(100.0, max(0.0, pct)), 2)
  end

  defp compute_rate(direct, in_rate, out_rate) do
    case to_float(direct) do
      value when is_float(value) ->
        Float.round(max(0.0, value), 2)

      nil ->
        in_val = max(0.0, to_float(in_rate) || 0.0)
        out_val = max(0.0, to_float(out_rate) || 0.0)
        Float.round(in_val + out_val, 2)
    end
  end

  defp normalize_edge_status(raw_status, utilization_pct, errors_per_sec, discards_per_sec) do
    case normalize_string(raw_status) do
      nil ->
        cond do
          errors_per_sec > 0.0 or discards_per_sec > 0.0 -> "error"
          utilization_pct >= 80.0 -> "degraded"
          true -> "up"
        end

      status ->
        String.downcase(status)
    end
  end

  defp normalize_coordinates(raw_lat, raw_lon) do
    lat = to_float(raw_lat)
    lon = to_float(raw_lon)

    cond do
      is_nil(lat) or is_nil(lon) -> {nil, nil}
      lat < -90.0 or lat > 90.0 -> {nil, nil}
      lon < -180.0 or lon > 180.0 -> {nil, nil}
      lat == 0.0 and lon == 0.0 -> {nil, nil}
      true -> {Float.round(lat, 6), Float.round(lon, 6)}
    end
  end

  defp serialize_frame(snap) do
    captured_at =
      case get_value(snap, :captured_at) do
        %DateTime{} = dt -> DateTime.to_iso8601(dt)
        other -> normalize_string(other)
      end

    nodes = get_value(snap, :nodes) || []
    edges = get_value(snap, :edges) || []

    %{
      id: get_value(snap, :id),
      captured_at: captured_at,
      snapshot_version: get_value(snap, :snapshot_version) || @snapshot_version,
      node_count: get_value(snap, :node_count) || length(nodes),
      edge_count: get_value(snap, :edge_count) || length(edges),
      nodes: nodes,
      edges: edges
    }
  end

  defp normalize_captured_at(%DateTime{} = dt), do: dt
  defp normalize_captured_at(_), do: DateTime.utc_now()

  defp parse_optional_datetime(nil, _field), do: {:ok, nil}
  defp parse_optional_datetime("", _field), do: {:ok, nil}
  defp parse_optional_datetime(%DateTime{} = dt, _field), do: {:ok, dt}

  defp parse_optional_datetime(value, field) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> {:ok, dt}
      {:error, _} -> {:error, {:invalid_request, "#{field} must be a valid ISO8601 timestamp"}}
    end
  end

  defp parse_optional_datetime(_value, field) do
    {:error, {:invalid_request, "#{field} must be a valid ISO8601 timestamp"}}
  end

  defp parse_limit(nil), do: {:ok, @default_limit}
  defp parse_limit(""), do: {:ok, @default_limit}

  defp parse_limit(value) when is_integer(value) and value >= 1 do
    {:ok, min(value, @max_limit)}
  end

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed >= 1 -> {:ok, min(parsed, @max_limit)}
      _ -> {:error, {:invalid_request, "limit must be a positive integer"}}
    end
  end

  defp parse_limit(_value) do
    {:error, {:invalid_request, "limit must be a positive integer"}}
  end

  defp map_param(params, key) when is_atom(key) do
    Map.get(params, Atom.to_string(key), Map.get(params, key))
  end

  defp get_value(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp normalize_string(nil), do: nil

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(value) when is_atom(value) do
    value |> Atom.to_string() |> normalize_string()
  end

  defp normalize_string(_value), do: nil

  defp normalize_bool(value) when is_boolean(value), do: value
  defp normalize_bool(_value), do: nil

  defp to_float(value) when is_float(value), do: value
  defp to_float(value) when is_integer(value), do: value * 1.0

  defp to_float(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp to_float(_value), do: nil

  defp round_float(raw, min_val, max_val) do
    case to_float(raw) do
      nil -> nil
      value -> value |> max(min_val) |> min(max_val) |> Float.round(2)
    end
  end

  defp non_neg_int(value) when is_integer(value) and value >= 0, do: value
  defp non_neg_int(value) when is_float(value) and value >= 0.0, do: trunc(value)

  defp non_neg_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed >= 0 -> parsed
      _ -> nil
    end
  end

  defp non_neg_int(_value), do: nil

  defp positive_int(value, _default) when is_integer(value) and value >= 1, do: value
  defp positive_int(_value, default), do: default
end
