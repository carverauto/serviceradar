defmodule ServiceRadarWebNGWeb.Admin.CollectorLive.Index do
  @moduledoc """
  LiveView for the unified Data Collectors control plane across Kubernetes,
  Docker Compose, edge host, and edge leaf deployments.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Edge.CollectorFleet
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.PubSub, as: EdgeCollectorPubSub
  alias ServiceRadarWebNG.Capabilities
  alias ServiceRadarWebNG.Collectors.PubSub, as: CollectorPubSub
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator
  alias ServiceRadarWebNG.Edge.CollectorEnrollment
  alias ServiceRadarWebNG.Edge.NatsDeploymentStatus
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Admin.CollectorLive.Page

  require Ash.Query

  @collector_types [
    {"Log Collector", :log_collector},
    {"Syslog (Flowgger)", :flowgger},
    {"OpenTelemetry", :otel},
    {"Flow Collector", :flow_collector},
    {"NetFlow Collector", :netflow},
    {"sFlow Collector", :sflow},
    {"SNMP Trap Receiver", :trapd},
    {"BMP Collector", :bmp},
    {"gNMI Collector", :gnmi},
    {"K8s Inventory", :k8s_inventory},
    {"Trivy Sidecar", :trivy_sidecar},
    {"Falcosidekick (Falco)", :falcosidekick}
  ]

  @package_collector_types [
    {"Syslog Collector (Flowgger)", :flowgger},
    {"SNMP Trap Receiver", :trapd},
    {"NetFlow Collector", :netflow},
    {"sFlow Collector", :sflow},
    {"OpenTelemetry Collector", :otel},
    {"Falcosidekick (Falco)", :falcosidekick}
  ]

  @deployment_modes [
    {"Kubernetes", "kubernetes"},
    {"Docker Compose", "docker_compose"},
    {"Edge Host", "edge_host"},
    {"Edge Leaf", "edge_leaf"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.edge.manage") do
      if connected?(socket) do
        CollectorPubSub.subscribe_collectors()
        CollectorPubSub.subscribe_nats()
        Phoenix.PubSub.subscribe(ServiceRadar.PubSub, EdgeCollectorPubSub.collectors_topic())
        Process.send_after(self(), :refresh_deployments, 10_000)
      end

      socket =
        socket
        |> assign(:page_title, "Collectors")
        |> assign(:collector_types, @collector_types)
        |> assign(:package_collector_types, @package_collector_types)
        |> assign(:deployment_modes, @deployment_modes)
        |> assign(:collectors_enabled, Capabilities.collectors_enabled?())
        |> assign(:show_create_modal, false)
        |> assign(:show_details_modal, false)
        |> assign(:selected_package, nil)
        |> assign(:created_package, nil)
        |> assign(:created_download_token, nil)
        |> assign(:created_install_command, nil)
        |> assign(:created_install_command_error, nil)
        |> assign(:filter_mode, nil)
        |> assign(:filter_status, nil)
        |> assign(:filter_type, nil)
        |> load_account_status()
        |> assign(packages: [], grants: [], edge_sites: [])

      socket =
        if connected?(socket) do
          socket
          |> load_packages(scope)
          |> load_grants(scope)
          |> load_edge_sites(scope)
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
    scope = socket.assigns.current_scope

    case get_collector_detail(id, scope) do
      {:ok, collector} ->
        socket
        |> assign(:selected_package, collector)
        |> assign(:show_details_modal, true)

      {:error, :not_found} ->
        socket
        |> put_flash(:error, "Collector not found")
        |> push_navigate(to: ~p"/admin/collectors")

      {:error, _reason} ->
        socket
        |> put_flash(:error, "Failed to load collector details")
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
      scope = socket.assigns.current_scope

      collector_type = params["collector_type"]
      site = params["site"]
      hostname = params["hostname"]
      edge_site_id = params["edge_site_id"]
      edge_site_id = if edge_site_id == "", do: nil, else: edge_site_id

      base_url = ServiceRadarWebNGWeb.Endpoint.url()

      case create_package(scope, collector_type, site, hostname, edge_site_id, base_url) do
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
           |> load_packages(scope)
           |> put_flash(flash_kind, flash_message)}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Failed to create package")}
      end
    else
      {:noreply, put_flash(socket, :error, collectors_disabled_message())}
    end
  end

  def handle_event("revoke_package", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case CollectorFleet.revoke_collector(id, "Revoked from admin UI", scope: scope) do
      {:ok, _result} ->
        {:noreply,
         socket
         |> assign(:show_details_modal, false)
         |> assign(:selected_package, nil)
         |> load_packages(scope)
         |> load_grants(scope)
         |> put_flash(:info, "Collector revoked")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to revoke collector")}
    end
  end

  def handle_event("reenroll_collector", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case CollectorFleet.reenroll_collector(id, scope: scope) do
      {:ok, _result} ->
        socket =
          socket
          |> load_packages(scope)
          |> load_grants(scope)
          |> put_flash(:info, "Collector re-enrolled for a new generation")

        socket =
          if socket.assigns.show_details_modal && socket.assigns.selected_package &&
               socket.assigns.selected_package.id == id do
            load_package_details(socket, id)
          else
            socket
          end

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to re-enroll collector")}
    end
  end

  def handle_event("revoke_instance", %{"collector_id" => collector_id, "instance_id" => instance_id}, socket) do
    scope = socket.assigns.current_scope

    case CollectorFleet.revoke_instance(collector_id, instance_id, "Revoked from admin UI", scope: scope) do
      {:ok, _result} ->
        socket =
          socket
          |> load_packages(scope)
          |> load_grants(scope)
          |> put_flash(:info, "Collector instance revoked")

        socket =
          if socket.assigns.show_details_modal && socket.assigns.selected_package &&
               socket.assigns.selected_package.id == collector_id do
            load_package_details(socket, collector_id)
          else
            socket
          end

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to revoke collector instance")}
    end
  end

  def handle_event("filter", params, socket) do
    scope = socket.assigns.current_scope

    mode =
      if Map.has_key?(params, "deployment_mode"),
        do: normalize_filter(params["deployment_mode"]),
        else: socket.assigns.filter_mode

    status =
      if Map.has_key?(params, "status"),
        do: normalize_filter(params["status"]),
        else: socket.assigns.filter_status

    type =
      if Map.has_key?(params, "collector_type"),
        do: normalize_filter(params["collector_type"]),
        else: socket.assigns.filter_type

    {:noreply,
     socket
     |> assign(:filter_mode, mode)
     |> assign(:filter_status, status)
     |> assign(:filter_type, type)
     |> load_packages(scope)}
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
    scope = socket.assigns.current_scope

    {:noreply,
     socket
     |> load_account_status()
     |> load_packages(scope)
     |> load_grants(scope)}
  end

  # PubSub event handlers for real-time updates

  @impl true
  def handle_info(:refresh_deployments, socket) do
    Process.send_after(self(), :refresh_deployments, 10_000)
    scope = socket.assigns.current_scope

    socket =
      socket
      |> load_packages(scope)
      |> load_grants(scope)
      |> load_edge_sites(scope)

    socket =
      if socket.assigns.selected_package && socket.assigns.show_details_modal do
        load_package_details(socket, socket.assigns.selected_package.id)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:collector_instances_observed, _summary}, socket) do
    scope = socket.assigns.current_scope

    socket =
      socket
      |> load_packages(scope)
      |> load_grants(scope)

    socket =
      if socket.assigns.selected_package && socket.assigns.show_details_modal do
        load_package_details(socket, socket.assigns.selected_package.id)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:package_created, _package}, socket) do
    {:noreply, load_packages(socket, socket.assigns.current_scope)}
  end

  def handle_info({:package_updated, _package, _old_status, _new_status}, socket) do
    scope = socket.assigns.current_scope

    {:noreply,
     socket
     |> load_packages(scope)
     |> load_grants(scope)
     |> put_flash(:info, "Collector status updated")}
  end

  def handle_info({:package_revoked, _package}, socket) do
    scope = socket.assigns.current_scope

    {:noreply,
     socket
     |> load_packages(scope)
     |> load_grants(scope)
     |> put_flash(:info, "Collector revoked")}
  end

  def handle_info({:credential_created, _credential}, socket) do
    {:noreply, load_grants(socket, socket.assigns.current_scope)}
  end

  def handle_info({:credential_revoked, _credential}, socket) do
    {:noreply, load_grants(socket, socket.assigns.current_scope)}
  end

  def handle_info({:nats_status_updated, _status}, socket) do
    {:noreply, load_account_status(socket)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns), do: Page.page(assigns)

  # Data loading

  defp load_account_status(socket) do
    status = NatsDeploymentStatus.current()

    socket
    |> assign(:account_status, status.status)
    |> assign(:nats_url, status.nats_url)
    |> assign(:account_public_key, status.account_public_key)
  end

  defp load_packages(socket, scope) do
    filter_mode = socket.assigns[:filter_mode]
    filter_status = socket.assigns[:filter_status]
    filter_type = socket.assigns[:filter_type]

    fleet_filters =
      %{}
      |> maybe_put_filter(:deployment_mode, filter_mode)
      |> maybe_put_filter(:collector_type, filter_type)

    packages =
      case CollectorFleet.list_collectors(fleet_filters, scope: scope) do
        {:ok, summaries} ->
          summaries = Enum.take(summaries, 100)
          enriched_map = load_package_enrichments(Enum.map(summaries, & &1.id), scope)

          summaries
          |> Enum.map(&merge_enrichment(&1, Map.get(enriched_map, &1.id)))
          |> filter_by_deployment_status(filter_status)

        {:error, _} ->
          []
      end

    assign(socket, :packages, packages)
  end

  defp load_grants(socket, scope) do
    grants =
      case CollectorFleet.list_active_grants(scope: scope) do
        {:ok, rows} -> rows
        {:error, _} -> []
      end

    assign(socket, :grants, grants)
  end

  defp load_edge_sites(socket, scope) do
    sites =
      case EdgeSite
           |> Ash.Query.for_read(:read)
           |> Ash.Query.filter(deployment_status in ["active", "installed"])
           |> Ash.Query.sort(name: :asc)
           |> Ash.read(scope: scope) do
        {:ok, sites} -> sites
        {:error, _} -> []
      end

    assign(socket, :edge_sites, sites)
  end

  defp get_collector_detail(id, scope) do
    with {:ok, detail} <- CollectorFleet.get_collector(id, scope: scope) do
      enriched_map = load_package_enrichments([detail.id], scope)
      {:ok, merge_enrichment(detail, Map.get(enriched_map, detail.id))}
    end
  end

  defp load_package_enrichments([], _scope), do: %{}

  defp load_package_enrichments(ids, scope) do
    case CollectorPackage
         |> Ash.Query.for_read(:read)
         |> Ash.Query.filter(id in ^ids)
         |> Ash.Query.load([:edge_site, :deployment_status, managed_component: :current_operation])
         |> Ash.read(scope: scope) do
      {:ok, rows} -> Map.new(rows, &{&1.id, &1})
      {:error, _} -> %{}
    end
  end

  defp merge_enrichment(summary, nil) do
    summary
    |> Map.put_new(:deployment_status, to_string(summary.status))
    |> Map.put_new(:managed_component, nil)
    |> Map.put_new(:edge_site, nil)
    |> Map.put_new(:error_message, nil)
    |> Map.put_new(:instances, [])
  end

  defp merge_enrichment(summary, %CollectorPackage{} = package) do
    edge_site =
      case package.edge_site do
        %Ash.NotLoaded{} -> nil
        other -> other
      end

    managed_component =
      case package.managed_component do
        %Ash.NotLoaded{} -> nil
        other -> other
      end

    summary
    |> Map.put(:deployment_status, package.deployment_status || to_string(summary.status))
    |> Map.put(:managed_component, managed_component)
    |> Map.put(:edge_site, edge_site)
    |> Map.put(:error_message, package.error_message)
    |> Map.put_new(:instances, [])
  end

  defp filter_by_deployment_status(collectors, nil), do: collectors

  defp filter_by_deployment_status(collectors, status) do
    Enum.filter(collectors, fn collector ->
      collector.deployment_status == status || to_string(collector.status) == status
    end)
  end

  defp maybe_put_filter(filters, _key, nil), do: filters
  defp maybe_put_filter(filters, key, value), do: Map.put(filters, key, value)

  defp normalize_filter(nil), do: nil
  defp normalize_filter(""), do: nil
  defp normalize_filter(value) when is_binary(value), do: String.trim(value)
  defp normalize_filter(_), do: nil

  # Actions

  defp create_package(scope, collector_type, site, hostname, edge_site_id, base_url) do
    attrs = %{
      collector_type: String.to_existing_atom(collector_type),
      site: site,
      hostname: hostname,
      edge_site_id: edge_site_id
    }

    CollectorEnrollment.issue(attrs, scope.user, base_url)
  end

  defp collectors_disabled_message do
    "Collector onboarding is disabled for this deployment."
  end
end
