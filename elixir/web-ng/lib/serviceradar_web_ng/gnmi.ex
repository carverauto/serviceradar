defmodule ServiceRadarWebNG.Gnmi do
  @moduledoc """
  Shared API-first domain service for gNMI telemetry profiles, compiled target
  assignments, desired-state NATS KV synchronization, and unary `Capabilities`
  probing.

  Both the HTTP/JSON API controllers and LiveView UI delegate through this
  module so authorization (`scope:`), input validation, and auditing share one
  boundary.
  """

  use Boundary,
    top_level?: true,
    check: [apps: [:serviceradar_core]],
    deps: [
      ServiceRadar,
      ServiceRadarWebNG,
      ServiceRadarWebNG.Accounts,
      ServiceRadarWebNG.RBAC
    ],
    exports: :all

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Cluster.ClusterStatus
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Gnmi.CapabilitiesProbe
  alias ServiceRadar.Gnmi.DesiredStateCompiler
  alias ServiceRadar.Gnmi.DesiredStateSync
  alias ServiceRadar.Gnmi.GnmiProfile
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLDeviceMatcher
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNG.RBAC

  require Ash.Query

  @manage_permission "settings.networks.manage"
  @read_permissions ["settings.networks.manage", "devices.view"]
  @probe_permissions ["settings.networks.manage", "scans.execute", "devices.update"]
  @default_limit 200
  @max_limit 500
  @preview_candidate_limit 500

  @gnmi_ports [6030, 9339, 57_400, 50_051]

  @doc "Standard gNMI TCP ports offered in UI and API defaults."
  @spec standard_ports() :: [pos_integer()]
  def standard_ports, do: @gnmi_ports

  @doc "Returns available AI Fabric / GPU cluster and interface presets."
  @spec presets() :: [atom()]
  def presets, do: Presets.presets()

  @doc "Returns default subscriptions and metric_mappings for `preset`."
  @spec preset_defaults(atom() | String.t(), keyword()) :: %{
          subscriptions: [map()],
          metric_mappings: [map()]
        }
  def preset_defaults(preset, opts \\ []) do
    Presets.for_preset(preset, opts)
  end

  @doc "Lists gNMI profiles visible to `scope`."
  @spec list_profiles(Scope.t() | nil, keyword()) :: {:ok, [GnmiProfile.t()]} | {:error, term()}
  def list_profiles(scope, opts \\ []) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      query =
        GnmiProfile
        |> Ash.Query.for_read(:read, %{}, scope: scope)
        |> Ash.Query.sort(priority: :asc, inserted_at: :asc)
        |> Ash.Query.limit(normalize_limit(Keyword.get(opts, :limit)))

      Ash.read(query, scope: scope)
    end
  end

  @doc "Fetches one gNMI profile by ID."
  @spec get_profile(Scope.t() | nil, String.t()) ::
          {:ok, GnmiProfile.t()} | {:error, :not_found | term()}
  def get_profile(scope, id) when is_binary(id) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      GnmiProfile
      |> Ash.Query.for_read(:by_id, %{id: id}, scope: scope)
      |> Ash.read_one(scope: scope)
      |> ConfigurationRequest.require_record()
    end
  end

  def get_profile(scope, _id) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      {:error, :not_found}
    end
  end

  @doc "Creates a gNMI profile under `scope` and schedules desired-state reconciliation."
  @spec create_profile(Scope.t() | nil, map()) :: {:ok, GnmiProfile.t()} | {:error, term()}
  def create_profile(scope, attrs) when is_map(attrs) do
    with :ok <- require_authenticated(scope),
         :ok <- require_permission(scope, @manage_permission) do
      GnmiProfile
      |> Ash.Changeset.for_create(:create, attrs, scope: scope)
      |> Ash.create(scope: scope)
      |> notify_reconcile()
    end
  end

  @doc "Updates a gNMI profile under `scope` and schedules desired-state reconciliation."
  @spec update_profile(Scope.t() | nil, String.t(), map(), keyword()) ::
          {:ok, GnmiProfile.t()} | {:error, :not_found | term()}
  def update_profile(scope, id, attrs, opts \\ []) when is_binary(id) and is_map(attrs) do
    with :ok <- require_authenticated(scope),
         :ok <- require_permission(scope, @manage_permission),
         {:ok, profile} <- get_profile(scope, id) do
      profile
      |> Ash.Changeset.for_update(:update, attrs, scope: scope)
      |> ConfigurationRequest.constrain(opts)
      |> Ash.update(scope: scope)
      |> ConfigurationRequest.normalize_result()
      |> notify_reconcile()
    end
  end

  @doc "Deletes a gNMI profile under `scope` and schedules desired-state reconciliation."
  @spec delete_profile(Scope.t() | nil, String.t(), keyword()) :: :ok | {:error, term()}
  def delete_profile(scope, id, opts \\ []) when is_binary(id) do
    with :ok <- require_authenticated(scope),
         :ok <- require_permission(scope, @manage_permission),
         {:ok, profile} <- get_profile(scope, id) do
      profile
      |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
      |> ConfigurationRequest.constrain(opts)
      |> Ash.destroy(scope: scope)
      |> ConfigurationRequest.normalize_result()
      |> notify_reconcile()
    end
  end

  @doc "Triggers immediate compilation and NATS KV publish of gNMI desired state."
  @spec sync_profiles(Scope.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def sync_profiles(scope, opts \\ []) do
    with :ok <- require_authenticated(scope),
         :ok <- require_permission(scope, @manage_permission) do
      compiler = Keyword.get(opts, :compiler, DesiredStateCompiler)

      compiler_opts =
        opts
        |> Keyword.delete(:compiler)
        |> Keyword.put_new(:actor, SystemActor.system(:gnmi_api_sync))

      compiler.reconcile(compiler_opts)
    end
  end

  @doc """
  Previews target devices matched by a profile's SRQL `target_query` under `scope`.
  """
  @spec preview_targets(Scope.t() | nil, String.t(), keyword()) ::
          {:ok, %{count: non_neg_integer(), sample: [map()]}} | {:error, term()}
  def preview_targets(scope, target_query, opts \\ []) do
    with :ok <- require_authenticated(scope),
         :ok <- require_permission(scope, @manage_permission),
         {:ok, normalized} <- normalize_target_query(target_query),
         {:ok, ast} <- SRQLAst.parse(normalized) do
      sample_limit = Keyword.get(opts, :sample_limit, 10)
      filters = SRQLDeviceMatcher.extract_filters(ast)

      if Process.whereis(Repo) do
        candidate_uids =
          Repo.all(
            from(d in Device,
              where: is_nil(d.deleted_at) and d.is_available != false,
              select: d.uid,
              limit: ^@preview_candidate_limit
            )
          )

        case candidate_uids do
          [] ->
            {:ok, %{count: 0, sample: []}}

          uids ->
            with {:ok, matched_set} <-
                   SRQLDeviceMatcher.matching_uids(filters, uids, scope, log_prefix: "GnmiTargetPreview") do
              matched_list = MapSet.to_list(matched_set)

              sample =
                Repo.all(
                  from(d in Device,
                    where: d.uid in ^matched_list and is_nil(d.deleted_at),
                    order_by: [asc: d.hostname, asc: d.uid],
                    limit: ^sample_limit,
                    select: %{uid: d.uid, hostname: d.hostname, ip: d.ip, vendor_name: d.vendor_name, model: d.model}
                  )
                )

              {:ok, %{count: MapSet.size(matched_set), sample: sample}}
            end
        end
      else
        {:ok, %{count: 0, sample: []}}
      end
    end
  end

  @doc "Lists compiled gNMI target assignments."
  @spec list_assignments(Scope.t() | nil, map()) ::
          {:ok, [GnmiTargetAssignment.t()]} | {:error, term()}
  def list_assignments(scope, filters \\ %{}) when is_map(filters) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      query =
        GnmiTargetAssignment
        |> Ash.Query.for_read(:read, %{}, scope: scope)
        |> maybe_filter_field(:pool_id, filter_string(filters, "pool_id"))
        |> maybe_filter_field(:device_uid, filter_string(filters, "device_uid"))
        |> maybe_filter_field(:profile_id, filter_string(filters, "profile_id"))
        |> maybe_filter_sync_status(filter_string(filters, "sync_status"))
        |> Ash.Query.sort(updated_at: :desc)
        |> Ash.Query.limit(normalize_limit(Map.get(filters, "limit") || Map.get(filters, :limit)))

      Ash.read(query, scope: scope)
    end
  end

  @doc "Fetches one compiled gNMI target assignment by ID."
  @spec get_assignment(Scope.t() | nil, String.t()) ::
          {:ok, GnmiTargetAssignment.t()} | {:error, :not_found | term()}
  def get_assignment(scope, id) when is_binary(id) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      GnmiTargetAssignment
      |> Ash.Query.for_read(:by_id, %{id: id}, scope: scope)
      |> Ash.read_one(scope: scope)
      |> ConfigurationRequest.require_record()
    end
  end

  def get_assignment(scope, _id) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      {:error, :not_found}
    end
  end

  @doc """
  Batch-loads display metadata (`uid`, `hostname`, `ip`) for the given device
  UIDs in a single query.
  """
  @spec devices_by_uid(Scope.t() | nil, [String.t() | nil]) :: %{String.t() => map()}
  def devices_by_uid(scope, device_uids) when is_list(device_uids) do
    uids =
      device_uids
      |> Enum.map(&non_blank/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions),
         false <- uids == [],
         true <- is_pid(Process.whereis(Repo)) do
      from(d in Device,
        where: d.uid in ^uids and is_nil(d.deleted_at),
        select: %{uid: d.uid, hostname: d.hostname, ip: d.ip}
      )
      |> Repo.all()
      |> Map.new(&{&1.uid, &1})
    else
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  def devices_by_uid(_scope, _device_uids), do: %{}

  @doc """
  Lists compiled assignments for a single `device_uid` without raising when
  unavailable.
  """
  @spec assignments_for_device(Scope.t() | nil, String.t() | nil) :: [GnmiTargetAssignment.t()]
  def assignments_for_device(scope, device_uid) when is_binary(device_uid) and device_uid != "" do
    case list_assignments(scope, %{"device_uid" => device_uid, "limit" => 25}) do
      {:ok, list} -> list
      _ -> []
    end
  end

  def assignments_for_device(_scope, _device_uid), do: []

  @doc """
  Executes a targeted unary gNMI `Capabilities` probe through the collector pool.

  Resolves missing `pool_id` / `endpoint` / `tls_mode` / `server_name` /
  `credential_grant_id` defaults from existing `GnmiTargetAssignment` or
  `Device` metadata when `device_uid` is supplied.
  """
  @spec probe_capabilities(Scope.t() | nil, map(), keyword()) :: {:ok, map()} | {:error, term()}
  def probe_capabilities(scope, params, opts \\ []) when is_map(params) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @probe_permissions) do
      probe_module = Keyword.get(opts, :probe_module, CapabilitiesProbe)
      probe_opts = Keyword.delete(opts, :probe_module)
      enriched = enrich_probe_params(scope, params)
      probe_module.probe(enriched, probe_opts)
    end
  end

  @doc "Lists reusable `\"gnmi\"` credential secrets visible to `scope`."
  @spec list_gnmi_credentials(Scope.t() | nil) :: [NetworkCredentialSecret.t()]
  def list_gnmi_credentials(scope) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      NetworkCredentialSecret
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.filter(provider == "gnmi")
      |> Ash.Query.sort(name: :asc)
      |> Ash.read(scope: scope)
      |> case do
        {:ok, secrets} -> secrets
        _ -> []
      end
    else
      _ -> []
    end
  end

  @doc "Lists `\"gnmi\"` credential rules visible to `scope`."
  @spec list_gnmi_rules(Scope.t() | nil) :: [NetworkCredentialRule.t()]
  def list_gnmi_rules(scope) do
    with :ok <- require_authenticated(scope),
         :ok <- require_any_permission(scope, @read_permissions) do
      NetworkCredentialRule
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.filter(provider == "gnmi")
      |> Ash.Query.sort(priority: :asc, name: :asc)
      |> Ash.read(scope: scope)
      |> case do
        {:ok, rules} -> rules
        _ -> []
      end
    else
      _ -> []
    end
  end

  @doc "Discovers known collector pool IDs from profiles and target assignments."
  @spec known_pools(Scope.t() | nil) :: [String.t()]
  def known_pools(scope) do
    profile_pools =
      case list_profiles(scope) do
        {:ok, profiles} -> Enum.map(profiles, & &1.pool_id)
        _ -> []
      end

    (["pool-core-01"] ++ profile_pools)
    |> Enum.map(&String.trim(to_string(&1 || "")))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp enrich_probe_params(scope, params) do
    device_uid = filter_string(params, "device_uid")
    assignment = pick_assignment_for_probe(scope, device_uid, filter_string(params, "pool_id"))
    device = load_device_for_probe(device_uid)

    pool_id =
      filter_string(params, "pool_id") ||
        (assignment && assignment.pool_id) ||
        "pool-core-01"

    endpoint =
      filter_string(params, "endpoint") ||
        (assignment && assignment.endpoint) ||
        default_device_endpoint(device)

    server_name =
      filter_string(params, "server_name") ||
        (assignment && assignment.server_name) ||
        (device && non_blank(device.hostname))

    credential_grant_id =
      filter_string(params, "credential_grant_id") ||
        (assignment && assignment.credential_grant_id && to_string(assignment.credential_grant_id))

    %{
      "pool_id" => pool_id,
      "endpoint" => endpoint,
      "device_uid" => device_uid,
      "tls_mode" => filter_string(params, "tls_mode") || "verified_tls",
      "server_name" => server_name,
      "credential_grant_id" => credential_grant_id
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Map.new()
  end

  defp pick_assignment_for_probe(_scope, nil, _pool_id), do: nil

  defp pick_assignment_for_probe(scope, device_uid, pool_id) do
    assignments = assignments_for_device(scope, device_uid)

    if is_binary(pool_id) do
      Enum.find(assignments, &(&1.pool_id == pool_id)) || List.first(assignments)
    else
      List.first(assignments)
    end
  end

  defp load_device_for_probe(nil), do: nil

  defp load_device_for_probe(device_uid) do
    if Process.whereis(Repo) do
      Repo.one(
        from(d in Device,
          where: d.uid == ^device_uid and is_nil(d.deleted_at),
          limit: 1,
          select: %{uid: d.uid, ip: d.ip, hostname: d.hostname, metadata: d.metadata}
        )
      )
    end
  rescue
    _ -> nil
  end

  defp default_device_endpoint(nil), do: nil

  defp default_device_endpoint(%{ip: ip, metadata: metadata}) do
    host = non_blank(ip)

    port =
      case get_in(metadata || %{}, ["gnmi_candidate", "port"]) do
        p when is_integer(p) and p in 1..65_535 -> p
        _ -> 6030
      end

    if host do
      if String.contains?(host, ":") and not String.starts_with?(host, "[") do
        "[#{host}]:#{port}"
      else
        "#{host}:#{port}"
      end
    end
  end

  defp normalize_target_query(query) when is_binary(query) do
    trimmed = String.trim(query)

    cond do
      trimmed == "" -> {:ok, "in:devices"}
      String.starts_with?(trimmed, "in:") -> {:ok, trimmed}
      true -> {:ok, "in:devices " <> trimmed}
    end
  end

  defp normalize_target_query(_), do: {:error, :invalid_target_query}

  defp maybe_filter_field(query, _field, nil), do: query

  defp maybe_filter_field(query, :pool_id, val), do: Ash.Query.filter(query, pool_id == ^val)

  defp maybe_filter_field(query, :device_uid, val), do: Ash.Query.filter(query, device_uid == ^val)

  defp maybe_filter_field(query, :profile_id, val) do
    case Ecto.UUID.cast(val) do
      {:ok, uuid} -> Ash.Query.filter(query, profile_id == ^uuid)
      :error -> query
    end
  end

  @sync_statuses %{
    "pending" => :pending,
    "synced" => :synced,
    "failed" => :failed,
    "disabled" => :disabled,
    "draining" => :draining
  }

  defp maybe_filter_sync_status(query, nil), do: query

  defp maybe_filter_sync_status(query, status) do
    case Map.fetch(@sync_statuses, status) do
      {:ok, atom} -> Ash.Query.filter(query, sync_status == ^atom)
      :error -> query
    end
  end

  defp require_authenticated(%Scope{user: user}) when not is_nil(user), do: :ok
  defp require_authenticated(_), do: {:error, :unauthorized}

  defp require_permission(scope, permission) do
    if RBAC.can?(scope, permission), do: :ok, else: {:error, :forbidden}
  end

  defp require_any_permission(scope, permissions) do
    if Enum.any?(permissions, &RBAC.can?(scope, &1)), do: :ok, else: {:error, :forbidden}
  end

  defp normalize_limit(nil), do: @default_limit
  defp normalize_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)

  defp normalize_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {parsed, ""} -> normalize_limit(parsed)
      _ -> @default_limit
    end
  end

  defp normalize_limit(_), do: @default_limit

  # sobelow_skip ["DOS.StringToAtom"]
  defp filter_string(map, key) when is_map(map) do
    value = Map.get(map, key) || Map.get(map, String.to_atom(key))
    non_blank(value)
  end

  defp filter_string(_, _), do: nil

  defp notify_reconcile({:ok, _} = result) do
    schedule_reconcile()
    result
  end

  defp notify_reconcile(:ok = result) do
    schedule_reconcile()
    result
  end

  defp notify_reconcile(error), do: error

  # `GnmiProfile` fires `DesiredStateSync.reconcile/0` inside its Ash transaction
  # on the local node only; in multi-node deployments `web-ng` does not host
  # `DesiredStateSync`, so cast to the coordinator after commit as well.
  defp schedule_reconcile do
    case DesiredStateSync.whereis() do
      pid when is_pid(pid) ->
        DesiredStateSync.reconcile()

      nil ->
        self_node = Node.self()

        case find_coordinator() do
          node when is_atom(node) and node != self_node ->
            :rpc.cast(node, DesiredStateSync, :reconcile, [])
            :ok

          _ ->
            :ok
        end
    end
  end

  defp find_coordinator do
    ClusterStatus.find_coordinator()
  rescue
    _ -> nil
  end

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_), do: nil
end
