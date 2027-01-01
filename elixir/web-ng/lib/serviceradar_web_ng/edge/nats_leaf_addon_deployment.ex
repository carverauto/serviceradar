defmodule ServiceRadarWebNG.Edge.NatsLeafAddonDeployment do
  @moduledoc """
  Shared domain service for deploying or updating the `nats-leaf` native add-on
  assignment for an edge site.

  Used by both `Api.EdgeSiteController` (`POST /api/admin/edge-sites/:id/nats-leaf-addon`)
  and `Admin.EdgeSitesLive.Show` so HTTP JSON and LiveView share identical RBAC,
  package selection, config compilation, upsert, and redaction semantics.
  """

  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.NatsLeafConfigGenerator
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Plugins.AddonAssignments
  alias ServiceRadarWebNG.Plugins.AddonPackages
  alias ServiceRadarWebNG.RBAC

  require Ash.Query

  @addon_id "nats-leaf"
  @edge_permission "settings.edge.manage"
  @plugins_permission "settings.plugins.manage"
  @site_loads [:nats_leaf_server, :managed_component]
  @max_agents 200

  @doc "Canonical add-on identifier for the managed NATS leaf."
  @spec addon_id() :: String.t()
  def addon_id, do: @addon_id

  @doc """
  Checks that the caller scope is authenticated and holds both
  `#{@edge_permission}` and `#{@plugins_permission}`.
  """
  @spec authorize(term()) :: :ok | {:error, :unauthorized | :forbidden}
  def authorize(%Scope{user: user} = scope) when not is_nil(user) do
    if RBAC.can?(scope, @edge_permission) and RBAC.can?(scope, @plugins_permission) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  def authorize(_scope), do: {:error, :unauthorized}

  @doc """
  Deploys or updates the `nats-leaf` native add-on assignment for an edge site
  identified by UUID.
  """
  @spec deploy_for_site(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def deploy_for_site(site_id, params, opts \\ []) when is_map(params) do
    scope = Keyword.get(opts, :scope)
    actor = Keyword.get(opts, :actor)

    with :ok <- authorize(scope),
         {:ok, agent_uid} <- fetch_agent_uid(params),
         {:ok, site} <- load_site(site_id, scope, actor),
         {:ok, package} <- resolve_package(params, scope),
         {:ok, compiled_params} <- compile_params(site, params),
         {:ok, assignment} <- upsert_assignment(site, agent_uid, package, compiled_params, opts) do
      {:ok, build_response(site, package, assignment, compiled_params)}
    end
  end

  @doc """
  Deploys or updates the `nats-leaf` native add-on assignment for an already
  loaded `%EdgeSite{}`.
  """
  @spec deploy(EdgeSite.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def deploy(%EdgeSite{} = site, params, opts \\ []) when is_map(params) do
    scope = Keyword.get(opts, :scope)

    with :ok <- authorize(scope),
         {:ok, agent_uid} <- fetch_agent_uid(params),
         {:ok, package} <- resolve_package(params, scope),
         {:ok, compiled_params} <- compile_params(site, params),
         {:ok, assignment} <- upsert_assignment(site, agent_uid, package, compiled_params, opts) do
      {:ok, build_response(site, package, assignment, compiled_params)}
    end
  end

  @doc """
  Returns the latest approved `nats-leaf` `%AddonPackage{}`, or
  `{:error, :no_approved_package}` when none is approved.
  """
  @spec latest_approved_package(keyword()) ::
          {:ok, AddonPackage.t()} | {:error, :no_approved_package}
  def latest_approved_package(opts \\ []) do
    packages =
      AddonPackages.list_approved_latest(Keyword.put(opts, :addon_id, @addon_id))

    case Enum.find(packages, &(&1.addon_id == @addon_id and &1.status == :approved)) do
      %AddonPackage{} = package -> {:ok, package}
      nil -> {:error, :no_approved_package}
    end
  rescue
    _ -> {:error, :no_approved_package}
  end

  @doc """
  Lists agents available as deployment targets for an edge site. Fails closed to
  `[]` if the query errors.
  """
  @spec list_available_agents(Scope.t() | nil) :: [Agent.t()]
  def list_available_agents(scope) do
    query =
      Agent
      |> Ash.Query.for_read(:read)
      |> Ash.Query.sort(last_seen_time: :desc_nils_last)
      |> Ash.Query.limit(@max_agents)

    case Ash.read(query, scope: scope) do
      {:ok, agents} when is_list(agents) -> agents
      _ -> []
    end
  rescue
    _ -> []
  end

  @doc """
  Returns the default target agent UID for an edge site, preferring its managed
  `nats-leaf` component's `host_agent_id` when present.
  """
  @spec default_agent_uid(EdgeSite.t() | map() | nil) :: String.t()
  def default_agent_uid(%{managed_component: %ManagedComponent{component_type: @addon_id, host_agent_id: uid}})
      when is_binary(uid) and uid != "", do: uid

  def default_agent_uid(_site), do: ""

  @doc """
  Compiles the structured `nats-leaf` native add-on configuration map from an
  `EdgeSite`, its `NatsLeafServer`, and operator-supplied overrides.
  """
  @spec compile_params(EdgeSite.t() | map(), map()) ::
          {:ok, map()} | {:error, term()}
  def compile_params(%{} = site, params) when is_map(params) do
    with {:ok, leaf_server} <- resolve_leaf_server(site, params),
         {:ok, compile_opts} <- build_compile_opts(site, params) do
      NatsLeafConfigGenerator.compile_addon_config(site, leaf_server, compile_opts)
    end
  end

  @doc """
  Builds the redacted JSON-serializable response payload for a deployed
  `nats-leaf` add-on assignment.
  """
  @spec build_response(EdgeSite.t() | map(), AddonPackage.t() | map(), map(), map()) :: map()
  def build_response(site, package, assignment, compiled_params) do
    %{
      edge_site_id: site.id,
      agent_uid: assignment.agent_uid,
      assignment: %{
        id: assignment.id,
        agent_uid: assignment.agent_uid,
        addon_id: assignment.addon_id,
        addon_package_id: assignment.addon_package_id,
        edge_site_id: assignment.edge_site_id,
        enabled: assignment.enabled,
        inserted_at: assignment.inserted_at,
        updated_at: assignment.updated_at
      },
      package: %{
        id: package.id,
        addon_id: package.addon_id,
        name: package.name,
        version: package.version,
        status: package.status
      },
      config: NatsLeafConfigGenerator.redact_addon_config(compiled_params)
    }
  end

  @doc "Formats deployment error tuples into safe operator-facing messages."
  @spec format_error(term()) :: String.t()
  def format_error(:agent_uid_required), do: "agent_uid is required"
  def format_error(:invalid_addon_package_id), do: "addon_package_id must be a valid UUID"
  def format_error(:invalid_addon_package), do: "Selected package is not a nats-leaf add-on package"
  def format_error(:package_not_approved), do: "Selected nats-leaf add-on package is not approved"
  def format_error(:no_approved_package), do: "No approved nats-leaf add-on package is available"
  def format_error(:leaf_not_ready), do: "The NATS leaf server is not provisioned yet"
  def format_error(:not_found), do: "Edge site or package not found"
  def format_error(:forbidden), do: "You do not have permission to deploy the nats-leaf add-on"
  def format_error(:unauthorized), do: "Authentication required"
  def format_error({code, message}) when is_atom(code) and is_binary(message), do: message
  def format_error(_reason), do: "Failed to deploy nats-leaf add-on"

  defp fetch_agent_uid(params) do
    case present_string(param_value(params, "agent_uid")) do
      nil -> {:error, :agent_uid_required}
      uid -> {:ok, uid}
    end
  end

  defp load_site(site_id, scope, actor) do
    ash_opts =
      cond do
        not is_nil(scope) -> [scope: scope]
        not is_nil(actor) -> [actor: actor]
        true -> []
      end

    with {:ok, _uuid} <- Ecto.UUID.cast(site_id),
         {:ok, %EdgeSite{} = site} <-
           EdgeSite
           |> Ash.Query.for_read(:read)
           |> Ash.Query.filter(id == ^site_id)
           |> Ash.Query.load(@site_loads)
           |> Ash.read_one(ash_opts) do
      {:ok, site}
    else
      :error -> {:error, :not_found}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp resolve_package(params, scope) do
    case present_string(param_value(params, "addon_package_id")) do
      nil ->
        latest_approved_package(scope: scope)

      raw_id ->
        with {:ok, package_id} <- cast_uuid(raw_id, :invalid_addon_package_id),
             {:ok, %AddonPackage{} = package} <- AddonPackages.get(package_id, scope: scope),
             :ok <- ensure_nats_leaf_package(package),
             :ok <- ensure_approved_package(package) do
          {:ok, package}
        end
    end
  end

  defp cast_uuid(value, error_code) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, error_code}
    end
  end

  defp ensure_nats_leaf_package(%AddonPackage{addon_id: @addon_id}), do: :ok
  defp ensure_nats_leaf_package(_package), do: {:error, :invalid_addon_package}

  defp ensure_approved_package(%AddonPackage{status: :approved}), do: :ok
  defp ensure_approved_package(_package), do: {:error, :package_not_approved}

  defp resolve_leaf_server(site, params) do
    override_url = present_string(param_value(params, "upstream_url"))
    leaf_server = Map.get(site, :nats_leaf_server)

    cond do
      is_map(leaf_server) and is_binary(override_url) ->
        {:ok, Map.put(leaf_server, :upstream_url, override_url)}

      is_map(leaf_server) ->
        {:ok, leaf_server}

      is_binary(override_url) ->
        {:ok, %{upstream_url: override_url}}

      true ->
        {:error, :leaf_not_ready}
    end
  end

  defp build_compile_opts(site, params) do
    with {:ok, kex_opt} <- parse_optional_boolean(param_value(params, "require_hybrid_kex"), :require_hybrid_kex) do
      default_component_id =
        case Map.get(site, :managed_component) do
          %ManagedComponent{component_type: @addon_id, component_id: cid} when is_binary(cid) and cid != "" ->
            cid

          _ ->
            nil
        end

      opts =
        []
        |> maybe_put_opt(
          :managed_component_id,
          present_string(param_value(params, "managed_component_id")) || default_component_id
        )
        |> maybe_put_opt(:local_listen, present_string(param_value(params, "local_listen")))
        |> maybe_put_opt(:monitor_listen, present_string(param_value(params, "monitor_listen")))
        |> maybe_put_opt(:store_dir, present_string(param_value(params, "store_dir")))
        |> maybe_put_opt(:jetstream_max_memory, present_value(param_value(params, "jetstream_max_memory")))
        |> maybe_put_opt(:jetstream_max_file, present_value(param_value(params, "jetstream_max_file")))
        |> maybe_put_opt(:account, present_string(param_value(params, "account")))
        |> maybe_put_opt(:local_auth_file, present_string(param_value(params, "local_auth_file")))
        |> maybe_put_opt(:require_hybrid_kex, kex_opt)

      {:ok, opts}
    end
  end

  defp upsert_assignment(site, agent_uid, package, compiled_params, opts) do
    attrs = %{
      agent_uid: agent_uid,
      edge_site_id: site.id,
      addon_package_id: package.id,
      enabled: true,
      params: compiled_params
    }

    AddonAssignments.upsert(@addon_id, attrs, Keyword.take(opts, [:scope, :actor]))
  end

  defp parse_optional_boolean(nil, _field), do: {:ok, nil}
  defp parse_optional_boolean("", _field), do: {:ok, nil}
  defp parse_optional_boolean(value, _field) when is_boolean(value), do: {:ok, value}

  defp parse_optional_boolean(value, field) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> {:ok, nil}
      "true" -> {:ok, true}
      "false" -> {:ok, false}
      _ -> {:error, {:"invalid_#{field}", "#{field} must be a boolean"}}
    end
  end

  defp parse_optional_boolean(_value, field), do: {:error, {:"invalid_#{field}", "#{field} must be a boolean"}}

  defp param_value(params, key) when is_map(params) and is_binary(key) do
    case Map.fetch(params, key) do
      {:ok, value} -> value
      :error -> Map.get(params, existing_atom_key(key))
    end
  end

  defp existing_atom_key(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp present_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_string(_value), do: nil

  defp present_value(value) when is_binary(value), do: present_string(value)
  defp present_value(value) when is_integer(value), do: value
  defp present_value(_value), do: nil

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)
end
