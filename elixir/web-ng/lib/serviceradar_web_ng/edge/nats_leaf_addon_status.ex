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

  @doc """
  Loads observed `nats-leaf` `AddonStatus` rows keyed by `edge_site.id`.

  Resolves the host agent UID from each site's loaded `managed_component`
  first, then falls back to enabled `nats-leaf` `AddonAssignment` records for
  any remaining sites. Fails closed to `%{}` if lookups error.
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

    missing_site_ids =
      sites
      |> Enum.map(& &1.id)
      |> Enum.reject(&Map.has_key?(managed_agents, &1))

    site_to_agent = Map.merge(assignment_agents(missing_site_ids, opts), managed_agents)
    agent_uids = site_to_agent |> Map.values() |> Enum.uniq()

    (%{} = by_agent) = fetch_statuses(agent_uids, opts)

    Enum.reduce(site_to_agent, %{}, fn {site_id, agent_uid}, acc ->
      case Map.get(by_agent, agent_uid) do
        %AddonStatus{} = status -> Map.put(acc, site_id, status)
        _ -> acc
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
            Map.put_new(acc, assignment.edge_site_id, assignment.agent_uid)
          else
            acc
          end
        end)

      {:error, _} ->
        %{}
    end
  end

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
      value when is_boolean(value) -> value
      _ -> nil
    end
  end

  defp non_neg_int_detail(details, key) do
    case Map.get(details, key) do
      value when is_integer(value) and value >= 0 -> value
      _ -> nil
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
