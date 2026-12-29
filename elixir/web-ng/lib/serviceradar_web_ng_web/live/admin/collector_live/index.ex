defmodule ServiceRadarWebNGWeb.Admin.CollectorLive.Index do
  @moduledoc """
  LiveView for managing collector packages.

  This is a single-deployment UI - each instance serves one account.
  Schema context is implicit from the PostgreSQL search_path.

  Admin view for:
  - Creating collector packages (flowgger, trapd, netflow, otel, falcosidekick)
  - Viewing issued NATS credentials
  - Revoking collector credentials
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.NatsCredential
  alias ServiceRadarWebNG.Capabilities
  alias ServiceRadarWebNG.Collectors.PubSub, as: CollectorPubSub
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator
  alias ServiceRadarWebNG.Edge.CollectorEnrollment
  alias ServiceRadarWebNG.Edge.NatsDeploymentStatus
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Admin.CollectorLive.Page

  require Ash.Query

  @collector_types [
    {"Syslog Collector (Flowgger)", :flowgger},
    {"SNMP Trap Receiver", :trapd},
    {"NetFlow Collector", :netflow},
    {"OpenTelemetry Collector", :otel},
    {"Falcosidekick (Falco)", :falcosidekick}
  ]

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.edge.manage") do
      actor = get_actor(socket)

      # Subscribe to real-time updates for collectors
      if connected?(socket) do
        CollectorPubSub.subscribe_collectors()
        CollectorPubSub.subscribe_nats()
        Process.send_after(self(), :refresh_deployments, 10_000)
      end

      socket =
        socket
        |> assign(:page_title, "Collectors")
        |> assign(:collector_types, @collector_types)
        |> assign(:collectors_enabled, Capabilities.collectors_enabled?())
        |> assign(:show_create_modal, false)
        |> assign(:show_details_modal, false)
        |> assign(:selected_package, nil)
        |> assign(:created_package, nil)
        |> assign(:created_download_token, nil)
        |> assign(:created_install_command, nil)
        |> assign(:created_install_command_error, nil)
        |> assign(:filter_status, nil)
        |> assign(:filter_type, nil)
        |> load_account_status(actor)
        |> assign(packages: [], credentials: [], edge_sites: [])

      socket =
        if connected?(socket) do
          socket |> load_packages(actor) |> load_credentials(actor) |> load_edge_sites(actor)
        else
          socket
        end

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, "You don't have permission to access Edge Ops.")
       |> push_navigate(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params), do: socket

  defp apply_action(socket, :show, %{"id" => id}) do
    if connected?(socket), do: load_package_details(socket, id), else: socket
  end

  defp load_package_details(socket, id) do
    actor = get_actor(socket)

    case get_package(id, actor) do
      {:ok, package} ->
        socket
        |> assign(:selected_package, package)
        |> assign(:show_details_modal, true)

      {:error, :not_found} ->
        socket
        |> put_flash(:error, "Package not found")
        |> push_navigate(to: ~p"/admin/collectors")
    end
  end

  @impl true
  def handle_event("open_create_modal", _params, socket) do
    if socket.assigns.collectors_enabled do
      {:noreply, assign(socket, :show_create_modal, true)}
    else
      {:noreply, put_flash(socket, :error, collectors_disabled_message())}
    end
  end

  def handle_event("close_create_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_create_modal, false)
     |> assign(:created_package, nil)
     |> assign(:created_download_token, nil)
     |> assign(:created_install_command, nil)
     |> assign(:created_install_command_error, nil)}
  end

  def handle_event("close_details_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_details_modal, false)
     |> assign(:selected_package, nil)}
  end

  def handle_event("create_package", params, socket) do
    if socket.assigns.collectors_enabled do
      actor = get_actor(socket)

      collector_type = params["collector_type"]
      site = params["site"]
      hostname = params["hostname"]
      edge_site_id = params["edge_site_id"]
      edge_site_id = if edge_site_id == "", do: nil, else: edge_site_id

      base_url = ServiceRadarWebNGWeb.Endpoint.url()

      case create_package(actor, collector_type, site, hostname, edge_site_id, base_url) do
        {:ok, package, download_token} ->
          {command, command_error, flash_kind, flash_message} =
            case CollectorBundleGenerator.update_command(package, base_url: base_url) do
              {:ok, cmd} ->
                {cmd, nil, :info, "Collector package created"}

              {:error, :missing_signing_key} ->
                {nil, "Deployment onboarding public key is not configured.", :error,
                 "Collector package created, but deployment onboarding public key is not configured"}
            end

          {:noreply,
           socket
           |> assign(:created_package, package)
           |> assign(:created_download_token, download_token)
           |> assign(:created_install_command, command)
           |> assign(:created_install_command_error, command_error)
           |> load_packages(actor)
           |> put_flash(flash_kind, flash_message)}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Failed to create package")}
      end
    else
      {:noreply, put_flash(socket, :error, collectors_disabled_message())}
    end
  end

  def handle_event("revoke_package", %{"id" => id}, socket) do
    actor = get_actor(socket)

    case revoke_package(id, actor) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:show_details_modal, false)
         |> assign(:selected_package, nil)
         |> load_packages(actor)
         |> load_credentials(actor)
         |> put_flash(:info, "Package revoked")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to revoke package")}
    end
  end

  def handle_event("filter", params, socket) do
    actor = get_actor(socket)
    status = params["status"]
    type = params["collector_type"]

    {:noreply,
     socket
     |> assign(:filter_status, if(status == "", do: nil, else: status))
     |> assign(:filter_type, if(type == "", do: nil, else: type))
     |> load_packages(actor)}
  end

  def handle_event(event, _params, socket) when event in ["copy_command", "copy_token"] do
    text =
      case event do
        "copy_command" -> socket.assigns.created_install_command
        "copy_token" -> socket.assigns.created_download_token
      end

    if socket.assigns.show_create_modal and is_binary(text) do
      {:noreply,
       socket
       |> push_event("clipboard", %{text: text})
       |> put_flash(:info, "Copied to clipboard")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("refresh", _params, socket) do
    actor = get_actor(socket)

    {:noreply,
     socket
     |> load_account_status(actor)
     |> load_packages(actor)
     |> load_credentials(actor)}
  end

  # PubSub event handlers for real-time updates

  @impl true
  def handle_info(:refresh_deployments, socket) do
    Process.send_after(self(), :refresh_deployments, 10_000)
    actor = get_actor(socket)
    socket = socket |> load_packages(actor) |> load_edge_sites(actor)

    socket =
      if socket.assigns.selected_package && socket.assigns.show_details_modal do
        load_package_details(socket, socket.assigns.selected_package.id)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:package_created, _package}, socket) do
    actor = get_actor(socket)
    {:noreply, load_packages(socket, actor)}
  end

  def handle_info({:package_updated, _package, _old_status, _new_status}, socket) do
    actor = get_actor(socket)

    {:noreply,
     socket
     |> load_packages(actor)
     |> put_flash(:info, "Package status updated")}
  end

  def handle_info({:package_revoked, _package}, socket) do
    actor = get_actor(socket)

    {:noreply,
     socket
     |> load_packages(actor)
     |> load_credentials(actor)
     |> put_flash(:info, "Package revoked")}
  end

  def handle_info({:credential_created, _credential}, socket) do
    actor = get_actor(socket)
    {:noreply, load_credentials(socket, actor)}
  end

  def handle_info({:credential_revoked, _credential}, socket) do
    actor = get_actor(socket)
    {:noreply, load_credentials(socket, actor)}
  end

  def handle_info({:nats_status_updated, _status}, socket) do
    actor = get_actor(socket)
    {:noreply, load_account_status(socket, actor)}
  end

  # Catch-all for unhandled messages
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns), do: Page.page(assigns)

  # Data loading

  defp load_account_status(socket, _actor) do
    status = NatsDeploymentStatus.current()

    socket
    |> assign(:account_status, status.status)
    |> assign(:nats_url, status.nats_url)
    |> assign(:account_public_key, status.account_public_key)
  end

  defp load_packages(socket, actor) do
    filter_status = socket.assigns[:filter_status]
    filter_type = socket.assigns[:filter_type]

    query =
      CollectorPackage
      |> Ash.Query.for_read(:read)
      |> Ash.Query.load([:edge_site, :deployment_status, managed_component: :current_operation])
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(50)

    query =
      if filter_status do
        Ash.Query.filter(query, deployment_status == ^filter_status)
      else
        query
      end

    query =
      if filter_type do
        type_atom = String.to_existing_atom(filter_type)
        Ash.Query.filter(query, collector_type == ^type_atom)
      else
        query
      end

    packages =
      case Ash.read(query, actor: actor) do
        {:ok, packages} -> packages
        {:error, _} -> []
      end

    assign(socket, :packages, packages)
  end

  defp load_credentials(socket, actor) do
    credentials =
      case NatsCredential
           |> Ash.Query.for_read(:read)
           |> Ash.Query.sort(inserted_at: :desc)
           |> Ash.Query.limit(20)
           |> Ash.read(actor: actor) do
        {:ok, creds} -> creds
        {:error, _} -> []
      end

    assign(socket, :credentials, credentials)
  end

  defp load_edge_sites(socket, actor) do
    sites =
      case EdgeSite
           |> Ash.Query.for_read(:read)
           |> Ash.Query.filter(deployment_status in ["active", "installed"])
           |> Ash.Query.sort(name: :asc)
           |> Ash.read(actor: actor) do
        {:ok, sites} -> sites
        {:error, _} -> []
      end

    assign(socket, :edge_sites, sites)
  end

  # Actions

  defp create_package(actor, collector_type, site, hostname, edge_site_id, base_url) do
    attrs = %{
      collector_type: String.to_existing_atom(collector_type),
      site: site,
      hostname: hostname,
      edge_site_id: edge_site_id
    }

    CollectorEnrollment.issue(attrs, actor, base_url)
  end

  defp get_package(id, actor) do
    case CollectorPackage
         |> Ash.Query.for_read(:read)
         |> Ash.Query.load([:deployment_status, managed_component: :current_operation])
         |> Ash.Query.filter(id == ^id)
         |> Ash.read_one(actor: actor) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, package} -> {:ok, package}
      {:error, error} -> {:error, error}
    end
  end

  defp revoke_package(id, actor) do
    case get_package(id, actor) do
      {:ok, package} ->
        package
        |> Ash.Changeset.for_update(:revoke)
        |> Ash.Changeset.set_argument(:reason, "Revoked from admin UI")
        |> Ash.update(actor: actor)

      error ->
        error
    end
  end

  defp get_actor(socket) do
    case socket.assigns[:current_scope] do
      %{user: user} when not is_nil(user) -> user
      _ -> nil
    end
  end

  defp collectors_disabled_message do
    "Collector onboarding is disabled for this deployment."
  end
end
