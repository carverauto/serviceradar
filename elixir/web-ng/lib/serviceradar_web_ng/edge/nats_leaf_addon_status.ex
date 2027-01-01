defmodule ServiceRadarWebNG.Edge.NatsLeafAddonStatus do
  @moduledoc """
  Shared loader and redacted projection for `nats-leaf` native add-on health
  and JetStream storage status on edge sites.

  Used by `Api.EdgeSiteController`, `Admin.EdgeSitesLive.Index`, and
  `Admin.EdgeSitesLive.Show` so HTTP JSON and LiveView UI share identical
  status, connectivity, and storage semantics without raw JSON dumps.
  """

  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonStatus

  require Ash.Query

  @addon_id "nats-leaf"
  @max_int_detail_bytes 20

  @doc """
  Loads observed `nats-leaf` `AddonStatus` rows keyed by `edge_site.id`.

  Resolves the host agent UID from each site's loaded `managed_component`
  first, then falls back to enabled `nats-leaf` `AddonAssignment` records for
  any site with no managed agent or whose managed agent has no `AddonStatus`
  row (for example, after agent re-enrollment). Fails closed to `%{}` if
  lookups error.
  """
  @spec load_by_site([map()], keyword()) :: %{String.t() => AddonStatus.t()}
  def load_by_site(sites, opts \\ [])

  def load_by_site([], _opts), do: %{}

  def load_by_site(sites, opts) when is_list(sites) do
    managed_agents =
      Enum.reduce(sites, %{}, fn site, acc ->
        case managed_agent_uid(site) do
          uid when is_binary(uid) and uid != "" -> Map.put(acc, site.id, uid)
          _ -> acc
        end
      end)

    managed_uids = managed_agents |> Map.values() |> Enum.uniq()
    managed_statuses = fetch_statuses(managed_uids, opts)

    resolved_from_managed =
      Enum.reduce(managed_agents, %{}, fn {site_id, agent_uid}, acc ->
        case Map.get(managed_statuses, agent_uid) do
          %AddonStatus{} = status -> Map.put(acc, site_id, status)
          _ -> acc
        end
      end)

    missing_site_ids =
      sites
      |> Enum.map(& &1.id)
      |> Enum.reject(&Map.has_key?(resolved_from_managed, &1))

    fallback_agents = assignment_agents(missing_site_ids, opts)
    queried_uids = MapSet.new(managed_uids)

    fallback_uids =
      fallback_agents
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(queried_uids, &1))

    by_agent =
      if fallback_uids == [] do
        managed_statuses
      else
        Map.merge(managed_statuses, fetch_statuses(fallback_uids, opts))
      end

    Enum.reduce(fallback_agents, resolved_from_managed, fn {site_id, agent_uids}, acc ->
      case newest_status_for_agents(agent_uids, by_agent) do
        %AddonStatus{} = status -> Map.put(acc, site_id, status)
        nil -> acc
      end
    end)
  end

  @doc """
  Projects an `%AddonStatus{}` for the `nats-leaf` add-on into a redacted,
  JSON-serializable map containing lifecycle state, JetStream readiness,
  upstream link connectivity, and `store_dir` storage usage.
  """
  @spec project(AddonStatus.t() | nil) :: map() | nil
  def project(nil), do: nil

  def project(%AddonStatus{} = status) do
    details = if is_map(status.details), do: status.details, else: %{}
    file_store_bytes = non_neg_int_detail(details, "file_store_bytes")
    store_dir_bytes = non_neg_int_detail(details, "store_dir_bytes") || file_store_bytes

    %{
      agent_uid: status.agent_uid,
      status: status.state,
      active: status.active,
      jetstream_ready: bool_detail(details, "jetstream_ready"),
      upstream_connected: bool_detail(details, "upstream_connected"),
      store_dir: safe_string_detail(details, "store_dir"),
      file_store_bytes: file_store_bytes,
      memory_store_bytes: non_neg_int_detail(details, "memory_store_bytes"),
      store_dir_bytes: store_dir_bytes,
      leaf_remotes: non_neg_int_detail(details, "leaf_remotes"),
      version: status.version,
      arch: status.arch,
      restart_count: status.restart_count,
      degradation_reason: status.degradation_reason,
      last_health_at: status.last_health_at,
      reported_at: status.reported_at
    }
  end

  @doc """
  Maps a projected `nats-leaf` add-on status map to a `{label, variant}` tuple
  for UI badges. Distinguishes a healthy local leaf experiencing a WAN outage
  (`upstream_connected: false`) from a local process crash or degradation.
  """
  @spec display_state(map() | nil) :: {String.t(), String.t()}
  def display_state(nil), do: {"Not reported", "ghost"}

  def display_state(%{status: "running", upstream_connected: false}), do: {"Running (Upstream Disconnected)", "warning"}

  def display_state(%{status: "running", jetstream_ready: false}), do: {"Degraded", "warning"}

  def display_state(%{status: "running"}), do: {"Running", "success"}
  def display_state(%{status: "degraded"}), do: {"Degraded", "warning"}

  def display_state(%{status: status}) when status in ["unhealthy", "circuit_open", "failed", "stopped"],
    do: {humanize_state(status), "error"}

  def display_state(%{status: status}) when is_binary(status) and status != "", do: {humanize_state(status), "ghost"}

  def display_state(_), do: {"Unknown", "ghost"}

  @doc "Formats a non-negative byte count for compact UI display."
  @spec format_bytes(non_neg_integer() | nil) :: String.t()
  def format_bytes(bytes) when is_integer(bytes) and bytes >= 0 do
    cond do
      bytes < 1_024 -> "#{bytes} B"
      bytes < 1_048_576 -> "#{format_unit(bytes / 1_024)} KiB"
      bytes < 1_073_741_824 -> "#{format_unit(bytes / 1_048_576)} MiB"
      true -> "#{format_unit(bytes / 1_073_741_824)} GiB"
    end
  end

  def format_bytes(_), do: "—"

  defp format_unit(value), do: :erlang.float_to_binary(value, decimals: 1)

  defp humanize_state(state) do
    state
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp managed_agent_uid(%{managed_component: %ManagedComponent{host_agent_id: uid}}), do: uid
  defp managed_agent_uid(_), do: nil

  defp assignment_agents([], _opts), do: %{}

  defp assignment_agents(site_ids, opts) do
    query =
      AddonAssignment
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(edge_site_id in ^site_ids and addon_id == ^@addon_id and enabled == true)

    case Ash.read(query, opts) do
      {:ok, assignments} ->
        Enum.reduce(assignments, %{}, fn assignment, acc ->
          if is_binary(assignment.edge_site_id) and is_binary(assignment.agent_uid) do
            Map.update(acc, assignment.edge_site_id, [assignment.agent_uid], fn uids ->
              [assignment.agent_uid | uids]
            end)
          else
            acc
          end
        end)

      {:error, _} ->
        %{}
    end
  end

  defp newest_status_for_agents(agent_uids, by_agent) do
    agent_uids
    |> Enum.uniq()
    |> Enum.flat_map(fn uid ->
      case Map.get(by_agent, uid) do
        %AddonStatus{} = status -> [status]
        _ -> []
      end
    end)
    |> Enum.max_by(&status_sort_key/1, fn -> nil end)
  end

  defp status_sort_key(%AddonStatus{reported_at: %DateTime{} = dt}), do: {1, DateTime.to_unix(dt, :microsecond)}

  defp status_sort_key(%AddonStatus{last_health_at: %DateTime{} = dt}), do: {1, DateTime.to_unix(dt, :microsecond)}

  defp status_sort_key(_), do: {0, 0}

  defp fetch_statuses([], _opts), do: %{}

  defp fetch_statuses(agent_uids, opts) do
    query =
      AddonStatus
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(agent_uid in ^agent_uids and addon_id == ^@addon_id)

    case Ash.read(query, opts) do
      {:ok, statuses} -> Map.new(statuses, &{&1.agent_uid, &1})
      {:error, _} -> %{}
    end
  end

  defp bool_detail(details, key) do
    case Map.get(details, key) do
      value when is_boolean(value) ->
        value

      value when is_binary(value) ->
        case value |> String.trim() |> String.downcase() do
          "true" -> true
          "false" -> false
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp non_neg_int_detail(details, key) do
    case Map.get(details, key) do
      value when is_integer(value) and value >= 0 ->
        value

      value when is_binary(value) ->
        trimmed = String.trim(value)

        if byte_size(trimmed) > 0 and byte_size(trimmed) <= @max_int_detail_bytes do
          case Integer.parse(trimmed) do
            {n, ""} when n >= 0 -> n
            _ -> nil
          end
        end

      _ ->
        nil
    end
  end

  defp safe_string_detail(details, key) do
    case Map.get(details, key) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed != "" and not String.contains?(trimmed, "-----BEGIN "), do: trimmed

      _ ->
        nil
    end
  end
end
