defmodule ServiceRadarWebNGWeb.Admin.EdgeSitesLive.Show do
  @moduledoc """
  LiveView for viewing edge site details and downloading configuration bundles.
  """
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.ManagedDeploymentComponents

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadarWebNG.Capabilities
  alias ServiceRadarWebNG.Edge.EdgeSiteBundles
  alias ServiceRadarWebNG.Edge.NatsLeafAddonDeployment
  alias ServiceRadarWebNG.Edge.NatsLeafAddonStatus
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Settings.Shell

  require Ash.Query

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.edge.manage") do
      socket =
        assign(socket,
          page_title: "Edge Site",
          site: nil,
          site_id: id,
          nats_leaf_addon: nil,
          nats_leaf_package: nil,
          available_agents: [],
          deploy_agent_uid: "",
          can_deploy_addon: NatsLeafAddonDeployment.authorize(scope) == :ok
        )

      if connected?(socket) do
        Process.send_after(self(), :refresh_deployments, 10_000)
        {:ok, reload_site(socket)}
      else
        {:ok, socket}
      end
    else
      {:ok,
       socket
       |> put_flash(:error, "You don't have permission to access Edge Sites.")
       |> push_navigate(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_info(:refresh_deployments, socket) do
    Process.send_after(self(), :refresh_deployments, 10_000)
    {:noreply, reload_site(socket)}
  end

  defp reload_site(socket) do
    scope = socket.assigns.current_scope

    case load_site(socket.assigns.site_id, scope) do
      {:ok, site} ->
        addon_status =
          [site]
          |> NatsLeafAddonStatus.load_by_site(scope: scope)
          |> Map.get(site.id)
          |> NatsLeafAddonStatus.project()

        nats_leaf_package =
          case NatsLeafAddonDeployment.latest_approved_package(scope: scope) do
            {:ok, package} -> package
            {:error, _} -> nil
          end

        available_agents = NatsLeafAddonDeployment.list_available_agents(scope)
        current_uid = socket.assigns[:deploy_agent_uid]
        default_uid = NatsLeafAddonDeployment.default_agent_uid(site)

        deploy_agent_uid =
          cond do
            is_binary(current_uid) and current_uid != "" -> current_uid
            default_uid != "" -> default_uid
            match?([_ | _], available_agents) -> hd(available_agents).uid
            true -> ""
          end

        socket
        |> assign(
          page_title: site.name,
          site: site,
          leaf_server: site.nats_leaf_server,
          nats_leaf_addon: addon_status,
          nats_leaf_package: nats_leaf_package,
          available_agents: available_agents,
          deploy_agent_uid: deploy_agent_uid,
          can_deploy_addon: NatsLeafAddonDeployment.authorize(scope) == :ok,
          collectors_enabled: Capabilities.collectors_enabled?()
        )
        |> load_collectors(site.id, scope)

      {:error, _} ->
        socket
        |> put_flash(:error, "Unable to load edge site")
        |> push_navigate(to: ~p"/admin/edge-sites")
    end
  end

  @impl true
  def handle_event("download_bundle", _params, socket) do
    site = socket.assigns.site
    leaf_server = socket.assigns.leaf_server

    case EdgeSiteBundles.build(site, leaf_server) do
      {:ok, tarball, filename} ->
        {:noreply,
         push_event(socket, "download", %{
           filename: filename,
           content: Base.encode64(tarball),
           content_type: "application/gzip"
         })}

      {:error, :leaf_not_ready} ->
        {:noreply, put_flash(socket, :error, "The NATS leaf server is not provisioned yet")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to generate bundle: #{inspect(reason)}")}
    end
  end

  def handle_event("regenerate_config", _params, socket) do
    leaf_server = socket.assigns.leaf_server
    scope = socket.assigns.current_scope

    case regenerate_config(leaf_server, scope) do
      {:ok, _updated} ->
        site_id = socket.assigns.site.id

        case load_site(site_id, scope) do
          {:ok, site} ->
            {:noreply,
             socket
             |> assign(:site, site)
             |> assign(:leaf_server, site.nats_leaf_server)
             |> put_flash(:info, "Configuration regenerated")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to reload site")}
        end

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to regenerate: #{inspect(reason)}")}
    end
  end

  def handle_event("update_nats_url", %{"nats_leaf_url" => url}, socket) do
    site = socket.assigns.site
    scope = socket.assigns.current_scope

    case update_site(site, %{nats_leaf_url: url}, scope) do
      {:ok, updated_site} ->
        {:noreply,
         socket
         |> assign(:site, updated_site)
         |> put_flash(:info, "NATS URL updated")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to update URL")}
    end
  end

  def handle_event("deploy_nats_leaf_addon", params, socket) do
    site = socket.assigns.site
    scope = socket.assigns.current_scope

    case NatsLeafAddonDeployment.deploy(site, params, scope: scope) do
      {:ok, result} ->
        {:noreply,
         socket
         |> assign(:deploy_agent_uid, result.agent_uid)
         |> put_flash(:info, "Deployed nats-leaf add-on v#{result.package.version} to #{result.agent_uid}")
         |> reload_site()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, NatsLeafAddonDeployment.format_error(reason))}
    end
  end

  def handle_event("delete_site", _params, socket) do
    site = socket.assigns.site
    scope = socket.assigns.current_scope

    case Ash.destroy(site, scope: scope) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Edge site deleted")
         |> push_navigate(to: ~p"/admin/edge-sites")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to delete site")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/admin/edge-sites"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <%= if @site do %>
          <div class="flex flex-wrap items-center justify-between gap-4">
            <div>
              <div class="text-sm ">
                <ul>
                  <li><.link navigate={~p"/admin/edge-sites"}>Edge Sites</.link></li>
                  <li>{@site.name}</li>
                </ul>
              </div>
              <h1 class="text-2xl font-semibold text-sr-ink">{@site.name}</h1>
              <p class="text-sm text-sr-muted font-mono">{@site.slug}</p>
            </div>
            <div class="flex gap-2">
              <.ui_button
                variant="primary"
                size="sm"
                phx-click="download_bundle"
                disabled={@leaf_server == nil or @leaf_server.status == :pending}
              >
                <.icon name="hero-arrow-down-tray" class="size-4" /> Download Bundle
              </.ui_button>
            </div>
          </div>

          <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <.site_details_card site={@site} current_scope={@current_scope} />
            <.leaf_server_card
              leaf_server={@leaf_server}
              site={@site}
              current_scope={@current_scope}
            />
          </div>

          <.nats_leaf_addon_card
            addon={assigns[:nats_leaf_addon]}
            nats_leaf_package={assigns[:nats_leaf_package]}
            available_agents={assigns[:available_agents] || []}
            deploy_agent_uid={assigns[:deploy_agent_uid] || ""}
            leaf_server={@leaf_server}
            can_deploy_addon={Map.get(assigns, :can_deploy_addon, false)}
          />
          <.managed_deployment_details record={@site} />
          <.nats_url_card site={@site} />

          <.collectors_card
            collectors={@collectors}
            site={@site}
            collectors_enabled={@collectors_enabled}
          />

          <.danger_zone_card site={@site} />
        <% else %>
          <p class="text-sr-muted">Loading edge site...</p>
        <% end %>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp site_details_card(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div class="flex items-center gap-2">
          <.icon name="hero-building-office-2" class="size-4 text-sr-brand" />
          <span class="font-semibold text-sm">Site Details</span>
        </div>
      </:header>

      <div class="grid grid-cols-2 gap-4 text-sm">
        <div>
          <div class="text-xs uppercase tracking-wide text-sr-muted">Deployment</div>
          <.deployment_badge record={@site} />
        </div>
        <div>
          <div class="text-xs uppercase tracking-wide text-sr-muted">Created</div>
          <.user_time
            id={"admin-edge-site-#{@site.id}-inserted-at"}
            value={@site.inserted_at}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
            style={:compact}
          />
        </div>
        <div>
          <div class="text-xs uppercase tracking-wide text-sr-muted">Last Update</div>
          <span title="Latest installation update for managed deployments; not a heartbeat">{format_relative_time(
            last_update(@site)
          )}</span>
        </div>
        <div>
          <div class="text-xs uppercase tracking-wide text-sr-muted">Site ID</div>
          <code class="text-xs font-mono">{String.slice(@site.id, 0, 8)}...</code>
        </div>
      </div>
    </.ui_panel>
    """
  end

  defp leaf_server_card(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div class="flex items-center gap-2">
          <.icon name="hero-server" class="size-4 text-secondary" />
          <span class="font-semibold text-sm">NATS Leaf Server</span>
        </div>
        <.ui_button
          :if={@leaf_server && @leaf_server.status != :pending}
          variant="ghost"
          size="xs"
          phx-click="regenerate_config"
        >
          <.icon name="hero-arrow-path" class="size-3" /> Regenerate
        </.ui_button>
      </:header>

      <%= if @leaf_server do %>
        <div class="space-y-4">
          <div class="grid grid-cols-2 gap-4 text-sm">
            <div>
              <div class="text-xs uppercase tracking-wide text-sr-muted">Status</div>
              <%= if managed?(@site) do %>
                <.deployment_badge record={@site} />
              <% else %>
                <.leaf_status_badge status={@leaf_server.status} />
              <% end %>
            </div>
            <div>
              <div class="text-xs uppercase tracking-wide text-sr-muted">Upstream URL</div>
              <code class="text-xs font-mono">{@leaf_server.upstream_url}</code>
            </div>
            <div>
              <div class="text-xs uppercase tracking-wide text-sr-muted">Provisioned</div>
              <.user_time
                id={"admin-edge-site-#{@site.id}-leaf-provisioned-at"}
                value={@leaf_server.provisioned_at}
                timezone={@current_scope.user.timezone || "Etc/UTC"}
                style={:compact}
              />
            </div>
            <div>
              <div class="text-xs uppercase tracking-wide text-sr-muted">
                {if managed?(@site), do: "Installation Updated", else: "Connected"}
              </div>
              <.user_time
                id={"admin-edge-site-#{@site.id}-leaf-connected-at"}
                value={if managed?(@site), do: last_update(@site), else: @leaf_server.connected_at}
                timezone={@current_scope.user.timezone || "Etc/UTC"}
                style={:compact}
              />
            </div>
          </div>

          <%= if @leaf_server.cert_expires_at do %>
            <.cert_expiry_warning cert_expires_at={@leaf_server.cert_expires_at} />
          <% end %>
        </div>
      <% else %>
        <div class="text-center py-4 text-sm text-sr-muted">
          <.ui_spinner size="sm" />
          <span class="ml-2">Provisioning NATS leaf server...</span>
        </div>
      <% end %>
    </.ui_panel>
    """
  end

  defp nats_leaf_addon_card(assigns) do
    {label, variant} = NatsLeafAddonStatus.display_state(assigns.addon)
    assigns = assigns |> assign(:label, label) |> assign(:variant, variant)

    ~H"""
    <.ui_panel id="nats-leaf-addon-status-card">
      <:header>
        <div class="flex items-center gap-2">
          <.icon name="hero-cube" class="size-4 text-sr-brand" />
          <span class="font-semibold text-sm">nats-leaf Native Add-on</span>
        </div>
        <.ui_badge variant={@variant} size="xs">{@label}</.ui_badge>
      </:header>

      <%= if @addon do %>
        <div class="grid grid-cols-2 lg:grid-cols-4 gap-4 text-sm">
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">JetStream</div>
            <div class="font-medium">
              {bool_label(@addon.jetstream_ready, "Ready", "Not ready")}
            </div>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Upstream Link</div>
            <div class="font-medium">
              {bool_label(@addon.upstream_connected, "Connected", "Disconnected")}
            </div>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Store Usage</div>
            <div class="font-mono text-xs">
              {NatsLeafAddonStatus.format_bytes(@addon.store_dir_bytes)}
            </div>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Memory Store</div>
            <div class="font-mono text-xs">
              {NatsLeafAddonStatus.format_bytes(@addon.memory_store_bytes)}
            </div>
          </div>
          <div :if={@addon.store_dir} class="col-span-2">
            <div class="text-xs uppercase tracking-wide text-sr-muted">Store Dir</div>
            <code class="text-xs font-mono">{@addon.store_dir}</code>
          </div>
          <div :if={@addon.version}>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Version</div>
            <code class="text-xs font-mono">{@addon.version}</code>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Restarts</div>
            <span class="font-mono text-xs">{@addon.restart_count}</span>
          </div>
        </div>

        <p
          :if={@addon.degradation_reason}
          id="nats-leaf-addon-degradation-reason"
          class={ui_alert_class(variant: "error", class: "mt-4 text-xs")}
        >
          {@addon.degradation_reason}
        </p>
      <% else %>
        <p class="text-sm text-sr-muted">
          No add-on status reported yet for this edge site.
        </p>
      <% end %>

      <div id="nats-leaf-addon-deploy-section" class="mt-4 border-t border-sr-border pt-4 space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <div class="text-xs uppercase tracking-wide text-sr-muted font-medium">
            Deploy NATS Leaf Add-on
          </div>
          <%= if @nats_leaf_package do %>
            <.ui_badge id="nats-leaf-addon-approved-package" variant="info" size="xs">
              Approved package: v{@nats_leaf_package.version}
            </.ui_badge>
          <% else %>
            <.ui_badge id="nats-leaf-addon-no-package" variant="warning" size="xs">
              No approved package
            </.ui_badge>
          <% end %>
        </div>

        <%= cond do %>
          <% not @can_deploy_addon -> %>
            <p class="text-xs text-sr-muted">
              Deploying the <code>nats-leaf</code>
              add-on requires both <code>settings.edge.manage</code>
              and <code>settings.plugins.manage</code> permissions.
            </p>
          <% is_nil(@nats_leaf_package) -> %>
            <p class={ui_alert_class(variant: "warning", class: "text-xs")}>
              No approved <code>nats-leaf</code>
              native add-on package is staged yet.
              Stage and approve one in
              <.link navigate={~p"/admin/addons"} class="font-medium underline">
                Add-on Packages
              </.link>
              before deploying.
            </p>
          <% true -> %>
            <form
              id="nats-leaf-addon-deploy-form"
              phx-submit="deploy_nats_leaf_addon"
              class="flex flex-wrap items-center gap-2"
            >
              <%= if @available_agents != [] do %>
                <select
                  id="nats-leaf-addon-agent-select"
                  name="agent_uid"
                  class={ui_field_class(size: "sm", class: "min-w-60 flex-1")}
                >
                  <%= for agent <- @available_agents do %>
                    <option value={agent.uid} selected={agent.uid == @deploy_agent_uid}>
                      {agent_option_label(agent)}
                    </option>
                  <% end %>
                </select>
              <% else %>
                <input
                  id="nats-leaf-addon-agent-input"
                  type="text"
                  name="agent_uid"
                  value={@deploy_agent_uid}
                  placeholder="agent-uid"
                  class={ui_field_class(size: "sm", mono: true, class: "min-w-60 flex-1")}
                />
              <% end %>
              <.ui_button
                id="deploy-nats-leaf-addon-btn"
                type="submit"
                variant="primary"
                size="sm"
                disabled={is_nil(@leaf_server)}
              >
                <.icon name="hero-rocket-launch" class="size-4" /> Deploy NATS Leaf Add-on
              </.ui_button>
            </form>
            <p :if={is_nil(@leaf_server)} class="text-xs text-sr-muted">
              Waiting for the site's NATS leaf server record to finish provisioning before deploying.
            </p>
        <% end %>
      </div>
    </.ui_panel>
    """
  end

  defp agent_option_label(%{name: name, uid: uid}) when is_binary(name) and name != "" and name != uid do
    "#{name} (#{uid})"
  end

  defp agent_option_label(%{uid: uid}), do: uid

  defp bool_label(true, true_label, _false_label), do: true_label
  defp bool_label(false, _true_label, false_label), do: false_label
  defp bool_label(_, _true_label, _false_label), do: "Unknown"

  defp nats_url_card(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div class="flex items-center gap-2">
          <.icon name="hero-link" class="size-4 text-accent" />
          <span class="font-semibold text-sm">Local NATS URL</span>
        </div>
      </:header>

      <form phx-submit="update_nats_url" class="flex gap-2">
        <input
          type="text"
          name="nats_leaf_url"
          value={@site.nats_leaf_url}
          class={ui_field_class(size: "sm", mono: true, class: "flex-1")}
          placeholder="nats://10.0.1.50:4222"
        />
        <.ui_button type="submit" variant="ghost" size="sm">
          Update
        </.ui_button>
      </form>
      <p class="text-xs text-sr-muted mt-2">
        This is the URL collectors will use to connect to the local NATS leaf server.
        Update this after deploying the leaf server with the correct IP address.
      </p>
    </.ui_panel>
    """
  end

  defp collectors_card(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div class="flex items-center gap-2">
          <.icon name="hero-cpu-chip" class="size-4 text-info" />
          <span class="font-semibold text-sm">Collectors at this Site</span>
        </div>
        <.ui_button
          :if={@collectors_enabled}
          variant="ghost"
          size="xs"
          navigate={~p"/admin/collectors"}
        >
          Manage Collectors
        </.ui_button>
      </:header>

      <%= if @collectors == [] do %>
        <div class="text-center py-4 text-sm text-sr-muted">
          No collectors assigned to this site.
          <.link
            :if={@collectors_enabled}
            navigate={~p"/admin/collectors"}
            class="text-sr-brand hover:underline"
          >
            Create a collector
          </.link>
          <%= if @collectors_enabled do %>
            and assign it to this site.
          <% else %>
            Collector onboarding is disabled for this deployment.
          <% end %>
        </div>
      <% else %>
        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "xs")}>
            <thead>
              <tr class="text-[11px] uppercase tracking-wide text-sr-muted">
                <th>Collector</th>
                <th>Type</th>
                <th>Deployment</th>
              </tr>
            </thead>
            <tbody>
              <%= for collector <- @collectors do %>
                <tr>
                  <td class="font-mono text-xs">{collector.user_name}</td>
                  <td><.collector_type_badge type={collector.collector_type} /></td>
                  <td><.deployment_badge record={collector} /></td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>
    </.ui_panel>
    """
  end

  defp danger_zone_card(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div class="flex items-center gap-2">
          <.icon name="hero-exclamation-triangle" class="size-4 text-error" />
          <span class="font-semibold text-sm text-error">Danger Zone</span>
        </div>
      </:header>

      <div class="flex items-center justify-between">
        <div>
          <div class="font-medium">Delete Edge Site</div>
          <p class="text-xs text-sr-muted">
            This will delete the edge site and all associated configuration.
            Collectors will need to be reassigned or will fall back to direct SaaS connection.
          </p>
        </div>
        <.ui_button
          phx-click="delete_site"
          data-confirm="Are you sure you want to delete this edge site? This action cannot be undone."
          size="sm"
          variant="danger"
        >
          Delete Site
        </.ui_button>
      </div>
    </.ui_panel>
    """
  end

  defp cert_expiry_warning(assigns) do
    days_until_expiry = DateTime.diff(assigns.cert_expires_at, DateTime.utc_now(), :day)

    {alert_class, message} =
      cond do
        days_until_expiry < 0 ->
          {"alert-error", "Certificate has expired!"}

        days_until_expiry < 7 ->
          {"alert-error", "Certificate expires in #{days_until_expiry} days!"}

        days_until_expiry < 30 ->
          {"alert-warning", "Certificate expires in #{days_until_expiry} days"}

        true ->
          {nil, nil}
      end

    assigns = assign(assigns, :alert_class, alert_class)
    assigns = assign(assigns, :message, message)
    assigns = assign(assigns, :days_until_expiry, days_until_expiry)

    ~H"""
    <%= if @alert_class do %>
      <div class={"alert #{@alert_class} text-xs"}>
        <.icon name="hero-exclamation-triangle" class="size-4" />
        <span>
          {@message} Regenerate the configuration to get new certificates.
        </span>
      </div>
    <% end %>
    """
  end

  defp leaf_status_badge(assigns) do
    variant =
      case assigns.status do
        :pending -> "warning"
        :provisioned -> "info"
        :connected -> "success"
        :disconnected -> "error"
        _ -> "ghost"
      end

    assigns = assign(assigns, :variant, variant)

    ~H"""
    <.ui_badge variant={@variant}>{@status}</.ui_badge>
    """
  end

  defp collector_type_badge(assigns) do
    {label, variant} =
      case assigns.type do
        :flowgger -> {"Syslog", "info"}
        :trapd -> {"SNMP", "secondary"}
        :netflow -> {"NetFlow", "accent"}
        :sflow -> {"sFlow", "accent"}
        :otel -> {"OTel", "primary"}
        _ -> {to_string(assigns.type), "ghost"}
      end

    assigns = assigns |> assign(:label, label) |> assign(:variant, variant)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@label}</.ui_badge>
    """
  end

  # Data loading

  defp load_site(id, scope) do
    case EdgeSite
         |> Ash.Query.for_read(:read)
         |> Ash.Query.filter(id == ^id)
         |> Ash.Query.load([:nats_leaf_server, :deployment_status, managed_component: :current_operation])
         |> Ash.read_one(scope: scope) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, site} -> {:ok, site}
      {:error, error} -> {:error, error}
    end
  end

  defp load_collectors(socket, site_id, scope) do
    collectors =
      case CollectorPackage
           |> Ash.Query.for_read(:read)
           |> Ash.Query.load([:deployment_status, managed_component: :current_operation])
           |> Ash.Query.filter(edge_site_id == ^site_id)
           |> Ash.Query.sort(inserted_at: :desc)
           |> Ash.read(scope: scope) do
        {:ok, packages} -> packages
        {:error, _} -> []
      end

    assign(socket, :collectors, collectors)
  end

  defp update_site(site, attrs, scope) do
    site
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(scope: scope)
  end

  defp regenerate_config(leaf_server, scope) do
    leaf_server
    |> Ash.Changeset.for_update(:reprovision, %{})
    |> Ash.update(scope: scope)
  end

  defp format_relative_time(nil), do: "Never"

  defp format_relative_time(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86_400)}d ago"
    end
  end
end
