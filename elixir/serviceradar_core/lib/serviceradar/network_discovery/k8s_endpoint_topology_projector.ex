defmodule ServiceRadar.NetworkDiscovery.K8sEndpointTopologyProjector do
  @moduledoc """
  Projects single-node Kubernetes LoadBalancer VIP -> hosting Node `HOSTED_ON`
  (and inverse `CONTAINS`) edges into Dgraph under `topo.ingestor ==
  "k8s_public_endpoints_v1"`.

  Precision rule: a `{cluster_id, ip}` VIP only emits a link when its active
  endpoint targets (preferring entries with `"ready" => true`, falling back to
  all entries only when none carry a boolean `"ready"` flag) resolve to exactly
  one unique `node_name`. Multi-node services/gateways are skipped so no false
  single-host edge is fabricated.

  Node names are always scoped by `cluster_id` and resolved through
  `platform.k8s_nodes_current.internal_ip` to an active `platform.ocsf_devices`
  row. Ambiguous IPs (matching more than one active device) and self-links are
  skipped.
  """

  use Oban.Worker,
    queue: :topology_projection,
    max_attempts: 3,
    unique: [period: :infinity, states: [:available, :scheduled]]

  alias ServiceRadar.Dgraph
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.DgraphPersist
  alias ServiceRadar.NetworkDiscovery.WorldWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport

  require Logger

  @ingestor "k8s_public_endpoints_v1"
  @protocol "k8s_inventory"
  @hosted_page_size 500
  @max_hosted_pages 200
  @debounce_seconds 30

  @doc "Ingestor name owning edges projected by this module."
  @spec ingestor() :: String.t()
  def ingestor, do: @ingestor

  @doc "Protocol tag written on edges projected by this module."
  @spec protocol() :: String.t()
  def protocol, do: @protocol

  @doc """
  Schedules a debounced post-commit reconciliation across active clusters.

  Safe no-op when Dgraph is unconfigured or Oban is unavailable (such as in
  unit tests), and never raises into snapshot ingestion callers.
  """
  @spec schedule() :: :ok
  def schedule do
    if dgraph_configured?() and ObanSupport.available?() do
      case %{} |> new(schedule_in: @debounce_seconds) |> ObanSupport.safe_insert() do
        {:ok, _job} ->
          :ok

        {:error, reason} ->
          Logger.warning("K8s endpoint topology projection could not be scheduled",
            reason: inspect(reason)
          )

          :ok
      end
    else
      :ok
    end
  rescue
    error ->
      Logger.warning(
        "K8s endpoint topology projection schedule failed: #{Exception.message(error)}"
      )

      :ok
  end

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: project_all()

  @doc """
  Reconciles all active LoadBalancer VIP -> Node `HOSTED_ON`/`CONTAINS` edges
  across all active clusters in Dgraph.
  """
  @spec project_all() :: :ok | {:error, term()}
  def project_all do
    if dgraph_configured?() do
      with {:ok, endpoint_rows} <- load_active_load_balancer_endpoints(),
           candidates = plan_endpoint_node_mappings(endpoint_rows),
           {:ok, desired_links} <- resolve_candidates(candidates),
           {:ok, existing_edges} <- fetch_existing_hosted_edges(),
           :ok <- upsert_desired_links(desired_links),
           :ok <- retire_stale_edges(existing_edges, desired_links) do
        maybe_enqueue_world_reconcile(existing_edges, desired_links)
        :ok
      end
    else
      :ok
    end
  end

  @doc """
  Groups active LoadBalancer endpoint rows by `{cluster_id, ip}` and returns
  candidates only when a group maps to exactly one unique backend `node_name`.

  When any target entry in a group carries a boolean `"ready"` key, only
  entries with `"ready" => true` are considered. If no entry carries a boolean
  `"ready"` key, all entries are considered.
  """
  @spec plan_endpoint_node_mappings([map()]) :: [
          %{
            cluster_id: String.t(),
            ip: String.t(),
            node_name: String.t(),
            observed_at: String.t() | nil
          }
        ]
  def plan_endpoint_node_mappings(endpoint_rows) when is_list(endpoint_rows) do
    endpoint_rows
    |> Enum.filter(&valid_endpoint_row?/1)
    |> Enum.group_by(fn row -> {String.trim(row.cluster_id), String.trim(row.ip)} end)
    |> Enum.flat_map(fn {{cluster_id, ip}, rows} ->
      targets = Enum.flat_map(rows, & &1.endpoint_targets)

      case single_node_name(targets) do
        {:ok, node_name} ->
          [
            %{
              cluster_id: cluster_id,
              ip: ip,
              node_name: node_name,
              observed_at: latest_observed_at(rows)
            }
          ]

        :skip ->
          []
      end
    end)
    |> Enum.sort_by(&{&1.cluster_id, &1.ip})
  end

  @doc """
  Resolves single-node endpoint candidates into `DgraphPersist` hosted link
  payloads using cluster-scoped node `internal_ip` mappings and unique active
  device UID mappings.

  Skips candidates with missing/unmapped endpoints, self-links, or a guest
  device that resolves to conflicting host devices across multiple VIPs.
  """
  @spec resolve_links(
          [map()],
          %{{String.t(), String.t()} => String.t()},
          %{String.t() => String.t()}
        ) :: [map()]
  def resolve_links(candidates, node_ips_by_cluster_and_name, device_uids_by_ip)
      when is_list(candidates) and is_map(node_ips_by_cluster_and_name) and
             is_map(device_uids_by_ip) do
    candidates
    |> Enum.flat_map(fn candidate ->
      cluster_id = candidate.cluster_id
      ip = candidate.ip
      node_name = candidate.node_name
      observed_at = candidate.observed_at

      with internal_ip when is_binary(internal_ip) and internal_ip != "" <-
             Map.get(node_ips_by_cluster_and_name, {cluster_id, node_name}),
           host_uid when is_binary(host_uid) and host_uid != "" <-
             Map.get(device_uids_by_ip, internal_ip),
           guest_uid when is_binary(guest_uid) and guest_uid != "" <-
             Map.get(device_uids_by_ip, ip),
           false <- guest_uid == host_uid,
           observed when is_binary(observed) and observed != "" <- observed_at do
        [
          %{
            guest_device_id: guest_uid,
            host_device_id: host_uid,
            observed_at: observed,
            ingestor: @ingestor,
            protocol: @protocol
          }
        ]
      else
        _ -> []
      end
    end)
    |> resolve_guest_conflicts()
    |> Enum.sort_by(&{&1.guest_device_id, &1.host_device_id})
  end

  @doc """
  Returns existing Dgraph `HOSTED_ON` projection edges whose `{source, target}`
  pair is no longer present in `desired_links`.
  """
  @spec stale_edges([map()], [map()]) :: [map()]
  def stale_edges(existing_edges, desired_links)
      when is_list(existing_edges) and is_list(desired_links) do
    desired_pairs = MapSet.new(desired_links, &{&1.guest_device_id, &1.host_device_id})

    Enum.reject(existing_edges, fn edge ->
      case edge_pair(edge) do
        {:ok, pair} -> MapSet.member?(desired_pairs, pair)
        :error -> true
      end
    end)
  end

  defp resolve_candidates([]), do: {:ok, []}

  defp resolve_candidates(candidates) do
    node_keys =
      candidates
      |> Enum.map(&{&1.cluster_id, &1.node_name})
      |> Enum.uniq()

    with {:ok, node_ips} <- load_node_internal_ips(node_keys),
         ips =
           candidates
           |> Enum.flat_map(fn c -> [c.ip, Map.get(node_ips, {c.cluster_id, c.node_name})] end)
           |> Enum.filter(&(is_binary(&1) and &1 != ""))
           |> Enum.uniq(),
         {:ok, device_uids} <- load_unique_active_device_uids(ips) do
      {:ok, resolve_links(candidates, node_ips, device_uids)}
    end
  end

  defp load_active_load_balancer_endpoints do
    sql = """
    SELECT cluster_id, ip, endpoint_targets, observed_at
    FROM platform.public_endpoints_current
    WHERE deleted_at IS NULL
      AND exposure_class = 'LoadBalancer'
      AND ip IS NOT NULL
      AND btrim(ip) <> ''
      AND jsonb_typeof(endpoint_targets) = 'array'
      AND jsonb_array_length(endpoint_targets) > 0
    """

    case Repo.query(sql) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [cluster_id, ip, endpoint_targets, observed_at] ->
           %{
             cluster_id: cluster_id,
             ip: ip,
             endpoint_targets: endpoint_targets,
             observed_at: observed_at
           }
         end)}

      {:error, _reason} = error ->
        error
    end
  end

  defp load_node_internal_ips([]), do: {:ok, %{}}

  defp load_node_internal_ips(node_keys) do
    {cluster_ids, node_names} = Enum.unzip(node_keys)

    sql = """
    SELECT n.cluster_id, n.name, btrim(n.internal_ip)
    FROM platform.k8s_nodes_current AS n
    INNER JOIN unnest($1::text[], $2::text[]) AS wanted(cluster_id, name)
      ON n.cluster_id = wanted.cluster_id AND n.name = wanted.name
    WHERE n.deleted_at IS NULL
      AND n.internal_ip IS NOT NULL
      AND btrim(n.internal_ip) <> ''
    """

    case Repo.query(sql, [cluster_ids, node_names]) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Map.new(rows, fn [cluster_id, name, internal_ip] ->
           {{cluster_id, name}, internal_ip}
         end)}

      {:error, _reason} = error ->
        error
    end
  end

  defp load_unique_active_device_uids([]), do: {:ok, %{}}

  defp load_unique_active_device_uids(ips) do
    sql = """
    SELECT ip, uid
    FROM platform.ocsf_devices
    WHERE deleted_at IS NULL
      AND ip = ANY($1::text[])
    """

    case Repo.query(sql, [ips]) do
      {:ok, %{rows: rows}} ->
        uids_by_ip =
          rows
          |> Enum.group_by(fn [ip, _uid] -> ip end, fn [_ip, uid] -> uid end)
          |> Enum.reduce(%{}, fn
            {ip, [uid]}, acc when is_binary(uid) and uid != "" -> Map.put(acc, ip, uid)
            _ambiguous, acc -> acc
          end)

        {:ok, uids_by_ip}

      {:error, _reason} = error ->
        error
    end
  end

  defp fetch_existing_hosted_edges(cursor \\ "0x0", page \\ 0, acc \\ [])

  defp fetch_existing_hosted_edges(_cursor, page, _acc) when page >= @max_hosted_pages do
    {:error, :hosted_projection_page_limit_exceeded}
  end

  defp fetch_existing_hosted_edges(cursor, page, acc) do
    if Regex.match?(~r/^0x[0-9a-f]+$/, cursor) do
      query =
        "{ edges(func: eq(topo.ingestor, \"#{@ingestor}\"), first: #{@hosted_page_size}, after: #{cursor}) @filter(eq(topo.kind, \"HOSTED_ON\")) { uid observed_at: topo.last_seen source: topo.src { id: device.id } target: topo.dst { id: device.id } } }"

      case Dgraph.query(query) do
        {:ok, %{"edges" => edges}} when is_list(edges) ->
          if Enum.all?(edges, &valid_hosted_projection?/1) do
            next_acc = acc ++ edges

            if length(edges) < @hosted_page_size do
              {:ok, next_acc}
            else
              next_cursor = edges |> List.last() |> Map.fetch!("uid")
              fetch_existing_hosted_edges(next_cursor, page + 1, next_acc)
            end
          else
            {:error, :incomplete_hosted_projection_page}
          end

        {:error, _reason} = error ->
          error

        _ ->
          {:error, :incomplete_hosted_projection_page}
      end
    else
      {:error, :invalid_hosted_projection_cursor}
    end
  end

  defp upsert_desired_links([]), do: :ok
  defp upsert_desired_links(links), do: DgraphPersist.upsert_hosted_containment_links(links)

  defp retire_stale_edges(existing_edges, desired_links) do
    desired_guests = MapSet.new(desired_links, & &1.guest_device_id)

    existing_edges
    |> stale_edges(desired_links)
    |> Enum.reject(fn %{"source" => [%{"id" => source}]} ->
      MapSet.member?(desired_guests, source)
    end)
    |> Enum.reduce_while(:ok, fn %{
                                   "source" => [%{"id" => source}],
                                   "target" => [%{"id" => target}],
                                   "observed_at" => observed_at
                                 },
                                 :ok ->
      with :ok <- DgraphPersist.retire_contained_link(target, source, observed_at, @ingestor),
           :ok <- DgraphPersist.retire_hosted_link(source, target, observed_at, @ingestor) do
        {:cont, :ok}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp maybe_enqueue_world_reconcile(existing_edges, desired_links) do
    existing_pairs =
      existing_edges
      |> Enum.flat_map(fn edge ->
        case edge_pair(edge) do
          {:ok, pair} -> [pair]
          :error -> []
        end
      end)
      |> MapSet.new()

    desired_pairs = MapSet.new(desired_links, &{&1.guest_device_id, &1.host_device_id})

    if existing_pairs != desired_pairs do
      _ = WorldWorker.enqueue_reconcile()
    end

    :ok
  end

  defp valid_endpoint_row?(%{cluster_id: cluster_id, ip: ip, endpoint_targets: targets})
       when is_binary(cluster_id) and is_binary(ip) and is_list(targets) do
    String.trim(cluster_id) != "" and String.trim(ip) != "" and targets != []
  end

  defp valid_endpoint_row?(_), do: false

  defp single_node_name(targets) do
    map_targets = Enum.filter(targets, &is_map/1)

    selected =
      if Enum.any?(map_targets, &is_boolean(Map.get(&1, "ready"))) do
        Enum.filter(map_targets, &(Map.get(&1, "ready") == true))
      else
        map_targets
      end

    unique_nodes =
      selected
      |> Enum.map(&Map.get(&1, "node_name"))
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case unique_nodes do
      [node_name] -> {:ok, node_name}
      _ -> :skip
    end
  end

  defp resolve_guest_conflicts(links) do
    links
    |> Enum.group_by(& &1.guest_device_id)
    |> Enum.flat_map(fn {_guest, entries} ->
      unique_hosts = entries |> Enum.map(& &1.host_device_id) |> Enum.uniq()

      case unique_hosts do
        [_host] ->
          [Enum.max_by(entries, &observed_at_sort_key(&1.observed_at))]

        _ ->
          []
      end
    end)
  end

  defp latest_observed_at(rows) do
    rows
    |> Enum.map(&normalize_datetime(&1[:observed_at]))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] ->
        nil

      dts ->
        dts
        |> Enum.max(DateTime)
        |> DateTime.truncate(:second)
        |> DateTime.to_iso8601()
    end
  end

  defp normalize_datetime(%DateTime{} = dt), do: dt

  defp normalize_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp normalize_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp normalize_datetime(_), do: nil

  defp observed_at_sort_key(value) do
    case normalize_datetime(value) do
      %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
      nil -> 0
    end
  end

  defp valid_hosted_projection?(%{
         "uid" => uid,
         "source" => [%{"id" => source}],
         "target" => [%{"id" => target}],
         "observed_at" => observed_at
       }) do
    is_binary(uid) and is_binary(source) and is_binary(target) and is_binary(observed_at)
  end

  defp valid_hosted_projection?(_), do: false

  defp edge_pair(%{"source" => [%{"id" => source}], "target" => [%{"id" => target}]})
       when is_binary(source) and is_binary(target) do
    {:ok, {source, target}}
  end

  defp edge_pair(_), do: :error

  defp dgraph_configured?, do: match?({:ok, _}, Dgraph.url())
end
