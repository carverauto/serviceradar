defmodule ServiceRadarWebNGWeb.Api.EdgeSiteController do
  @moduledoc """
  JSON API for edge sites (customer locations running a NATS leaf server).

  Every action requires the `settings.edge.manage` RBAC permission, like
  `CollectorController`. Creating a site enqueues leaf provisioning
  (`ProvisionLeafWorker`); the bundle endpoint answers 409 `leaf_not_ready`
  until that has issued the leaf certificates.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.NatsLeafConfigGenerator
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Edge.EdgeSiteBundles
  alias ServiceRadarWebNG.Edge.NatsLeafAddonDeployment
  alias ServiceRadarWebNG.Edge.NatsLeafAddonStatus
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.ManagedDeploymentComponents

  require Ash.Query

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @permission "settings.edge.manage"
  @site_loads [:nats_leaf_server, :deployment_status, :managed_component]

  @doc "GET /api/admin/edge-sites"
  def index(conn, _params) do
    with :ok <- authorize(conn) do
      query =
        EdgeSite
        |> Ash.Query.for_read(:read)
        |> Ash.Query.load(@site_loads)
        |> Ash.Query.sort(inserted_at: :desc)

      with {:ok, sites} <- Ash.read(query, actor: actor(conn)) do
        addon_statuses = NatsLeafAddonStatus.load_by_site(sites, actor: actor(conn))
        json(conn, %{data: Enum.map(sites, &site_to_json(&1, Map.get(addon_statuses, &1.id)))})
      end
    end
  end

  @doc "POST /api/admin/edge-sites with `{name, slug?}`"
  def create(conn, params) do
    with :ok <- authorize(conn),
         {:ok, name} <- required_name(params) do
      attrs = maybe_put(%{name: name}, :slug, params["slug"])

      with {:ok, site} <-
             EdgeSite
             |> Ash.Changeset.for_create(:create, attrs)
             |> Ash.create(actor: actor(conn)),
           {:ok, site} <- load_site(site.id, conn) do
        conn
        |> put_status(:created)
        |> json(%{data: site_to_json(site)})
      end
    else
      {:error, :name_required} ->
        conn |> put_status(:bad_request) |> json(%{error: "name is required"})

      other ->
        other
    end
  end

  @doc "GET /api/admin/edge-sites/:id"
  def show(conn, %{"id" => id}) do
    with :ok <- authorize(conn),
         {:ok, site} <- load_site(id, conn) do
      addon_statuses = NatsLeafAddonStatus.load_by_site([site], actor: actor(conn))
      json(conn, %{data: site_to_json(site, Map.get(addon_statuses, site.id))})
    end
  end

  @doc "DELETE /api/admin/edge-sites/:id"
  def delete(conn, %{"id" => id}) do
    with :ok <- authorize(conn),
         {:ok, site} <- load_site(id, conn),
         :ok <- Ash.destroy(site, actor: actor(conn)) do
      send_resp(conn, :no_content, "")
    end
  end

  @doc """
  POST /api/admin/edge-sites/:id/bundle

  Returns the leaf bundle as `application/gzip`, or 409 `leaf_not_ready`.
  """
  def bundle(conn, %{"id" => id}) do
    with :ok <- authorize(conn),
         {:ok, site} <- load_site(id, conn) do
      case EdgeSiteBundles.build(site, site.nats_leaf_server) do
        {:ok, tarball, filename} ->
          conn
          |> put_resp_content_type("application/gzip")
          |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
          |> send_resp(200, tarball)

        {:error, :leaf_not_ready} ->
          conn |> put_status(:conflict) |> json(%{error: "leaf_not_ready"})

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  POST /api/admin/edge-sites/:id/nats-leaf-addon

  Deploys or updates the `nats-leaf` native add-on assignment for this edge site.
  Requires both `settings.edge.manage` and `settings.plugins.manage`.
  """
  def deploy_nats_leaf_addon(conn, %{"id" => id} = params) do
    scope = conn.assigns[:current_scope]
    service = nats_leaf_addon_deployment_module()

    with :ok <- service.authorize(scope),
         {:ok, result} <- service.deploy_for_site(id, params, scope: scope, actor: actor(conn)) do
      json(conn, %{data: result})
    else
      {:error, reason}
      when reason in [
             :agent_uid_required,
             :invalid_addon_package_id
           ] ->
        conn |> put_status(:bad_request) |> json(%{error: Atom.to_string(reason), message: format_deploy_error(reason)})

      {:error, reason}
      when reason in [
             :no_approved_package,
             :package_not_approved,
             :leaf_not_ready
           ] ->
        conn |> put_status(:conflict) |> json(%{error: Atom.to_string(reason), message: format_deploy_error(reason)})

      {:error, :invalid_addon_package} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "invalid_addon_package", message: format_deploy_error(:invalid_addon_package)})

      {:error, {code, message}} when is_atom(code) and is_binary(message) ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: Atom.to_string(code), message: message})

      other ->
        other
    end
  end

  defp load_site(id, conn) do
    with {:ok, _uuid} <- Ecto.UUID.cast(id),
         {:ok, %EdgeSite{} = site} <-
           EdgeSite
           |> Ash.Query.for_read(:read)
           |> Ash.Query.filter(id == ^id)
           |> Ash.Query.load(@site_loads)
           |> Ash.read_one(actor: actor(conn)) do
      {:ok, site}
    else
      :error -> {:error, :not_found}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  @doc false
  def site_to_json(site, addon_status \\ nil) do
    %{
      id: site.id,
      name: site.name,
      slug: site.slug,
      status: site.status,
      # Same deployment status and managed distinction the Edge Sites page renders.
      deployment_status: deployment_status(site),
      managed: ManagedDeploymentComponents.managed?(site),
      nats_leaf_url: site.nats_leaf_url,
      leaf_server: leaf_server_to_json(site.nats_leaf_server),
      nats_leaf_addon: NatsLeafAddonStatus.project(addon_status),
      inserted_at: site.inserted_at
    }
  end

  defp leaf_server_to_json(%{status: status, upstream_url: upstream_url} = leaf) do
    listen = Map.get(leaf, :local_listen)

    %{
      status: status,
      upstream_url: upstream_url,
      local_listen: listen,
      client_url: NatsLeafConfigGenerator.client_url(listen)
    }
  end

  defp leaf_server_to_json(_), do: nil

  defp deployment_status(%{deployment_status: status}) when is_binary(status), do: status
  defp deployment_status(_), do: nil

  defp required_name(%{"name" => name}) when is_binary(name) do
    case String.trim(name) do
      "" -> {:error, :name_required}
      trimmed -> {:ok, trimmed}
    end
  end

  defp required_name(_), do: {:error, :name_required}

  defp maybe_put(map, _key, value) when value in [nil, ""], do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp authorize(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        if RBAC.can?(scope, @permission), do: :ok, else: {:error, :forbidden}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp actor(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} when not is_nil(user) -> conn.assigns[:ash_actor] || user
      _ -> nil
    end
  end

  defp nats_leaf_addon_deployment_module do
    Application.get_env(:serviceradar_web_ng, :nats_leaf_addon_deployment, NatsLeafAddonDeployment)
  end

  defp format_deploy_error(reason), do: NatsLeafAddonDeployment.format_error(reason)
end
