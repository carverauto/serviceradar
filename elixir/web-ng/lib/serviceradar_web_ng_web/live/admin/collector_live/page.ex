defmodule ServiceRadarWebNGWeb.Admin.CollectorLive.Page do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Admin.CollectorLive.Dialogs
  import ServiceRadarWebNGWeb.ManagedDeploymentComponents

  alias ServiceRadarWebNGWeb.Settings.Shell

  def page(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/admin/collectors"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="flex flex-wrap items-center justify-between gap-4">
          <div>
            <h1 class="text-2xl font-semibold text-sr-ink">Collectors</h1>
            <p class="text-sm text-sr-muted">
              Unified inventory for Kubernetes, Docker Compose, and edge data collectors.
            </p>
          </div>
          <div class="flex gap-2">
            <.ui_button variant="ghost" size="sm" phx-click="refresh">
              <.icon name="hero-arrow-path" class="size-4" /> Refresh
            </.ui_button>
            <.ui_button
              :if={@collectors_enabled}
              variant="primary"
              size="sm"
              phx-click="open_create_modal"
              disabled={@account_status != :ready}
            >
              <.icon name="hero-plus" class="size-4" /> New Collector
            </.ui_button>
          </div>
        </div>

        <div :if={not @collectors_enabled} class={ui_alert_class("warning")}>
          <.icon name="hero-lock-closed" class="size-5" />
          <span>Collector onboarding is disabled for this deployment.</span>
        </div>

        <.account_status_card
          account_status={@account_status}
          nats_url={@nats_url}
          account_public_key={@account_public_key}
        />

        <.ui_panel>
          <:header>
            <div>
              <div class="text-sm font-semibold">Data Collectors</div>
              <p class="text-xs text-sr-muted">
                {@packages |> length()} collector(s)
              </p>
            </div>
            <div id="collector-filters" class="flex flex-wrap gap-2">
              <select
                name="deployment_mode"
                class={ui_field_class(size: "sm")}
                phx-change="filter"
                aria-label="Filter by deployment mode"
              >
                <option value="">All Modes</option>
                <%= for {label, value} <- @deployment_modes do %>
                  <option value={value} selected={@filter_mode == value}>{label}</option>
                <% end %>
              </select>
              <select
                name="status"
                class={ui_field_class(size: "sm")}
                phx-change="filter"
                aria-label="Filter by status"
              >
                <option value="">All Statuses</option>
                <option value="pending" selected={@filter_status == "pending"}>Pending</option>
                <option value="installed" selected={@filter_status == "installed"}>Installed</option>
                <option value="installing" selected={@filter_status == "installing"}>
                  Installing
                </option>
                <option value="failed" selected={@filter_status == "failed"}>Failed</option>
                <option value="ready" selected={@filter_status == "ready"}>Ready</option>
                <option value="downloaded" selected={@filter_status == "downloaded"}>
                  Downloaded
                </option>
                <option value="revoked" selected={@filter_status == "revoked"}>Revoked</option>
              </select>
              <select
                name="collector_type"
                class={ui_field_class(size: "sm")}
                phx-change="filter"
                aria-label="Filter by collector type"
              >
                <option value="">All Types</option>
                <%= for {label, value} <- @collector_types do %>
                  <option value={value} selected={@filter_type == to_string(value)}>{label}</option>
                <% end %>
              </select>
            </div>
          </:header>

          <div class="overflow-x-auto">
            <%= if @packages == [] do %>
              <div class="rounded-xl border border-dashed border-sr-line bg-sr-surface p-8 text-center">
                <div class="text-sm font-semibold text-sr-ink">No collectors found</div>
                <p class="mt-1 text-xs text-sr-muted">
                  <%= if @account_status == :ready do %>
                    Enroll a cluster collector or create a new edge collector package to start sending data.
                  <% else %>
                    NATS is not configured for this deployment, so collector packages cannot be created yet.
                  <% end %>
                </p>
              </div>
            <% else %>
              <table class={[ui_table_class(size: "sm"), "w-full"]}>
                <thead>
                  <tr class="text-xs uppercase tracking-wide text-sr-muted">
                    <th>Collector</th>
                    <th>Placement</th>
                    <th>Endpoints / IP</th>
                    <th>Status</th>
                    <th class="text-right">Actions</th>
                  </tr>
                </thead>
                <tbody>
                  <%= for package <- @packages do %>
                    <tr id={"collector-#{package.id}"} class="hover:bg-sr-subtle/30">
                      <td class="min-w-0 max-w-[240px]">
                        <div class="flex flex-wrap items-center gap-1.5 min-w-0">
                          <span
                            class="font-medium font-mono text-xs text-sr-ink truncate max-w-[180px]"
                            title={package.user_name}
                          >
                            {package.user_name}
                          </span>
                          <.collector_type_badge type={package.collector_type} size="xs" />
                        </div>
                        <div
                          class="mt-0.5 text-xs text-sr-muted font-mono truncate max-w-[220px]"
                          title={package.workload_identity || package.id}
                        >
                          {package.workload_identity || "#{String.slice(package.id, 0, 8)}..."}
                        </div>
                      </td>
                      <td class="min-w-0 max-w-[200px]">
                        <div class="space-y-0.5 min-w-0">
                          <div>
                            <.deployment_mode_badge mode={package.deployment_mode} />
                          </div>
                          <div class="text-xs min-w-0 break-words">
                            <.placement_cell package={package} />
                          </div>
                        </div>
                      </td>
                      <td class="text-xs font-mono text-sr-ink min-w-0">
                        <.endpoints_cell package={package} />
                      </td>
                      <td class="whitespace-nowrap">
                        <div class="flex flex-wrap items-center gap-1.5">
                          <.deployment_badge record={package} />
                          <span
                            :if={package.instance_count > 0 && package.certificate_status != :none}
                            class="text-[11px] text-sr-muted"
                          >
                            {package.certificate_status}
                          </span>
                        </div>
                        <div
                          :if={package.instance_count > 0}
                          class="mt-0.5 text-[11px] font-mono text-sr-muted"
                        >
                          {package.connected_instance_count}/{package.instance_count} connected
                        </div>
                      </td>
                      <td class="text-right whitespace-nowrap w-px">
                        <div class="flex items-center justify-end gap-1 whitespace-nowrap">
                          <.ui_button
                            variant="ghost"
                            size="xs"
                            navigate={~p"/admin/collectors/#{package.id}"}
                          >
                            View
                          </.ui_button>
                          <.ui_button
                            :if={revoked?(package) && package.component_id}
                            variant="ghost"
                            size="xs"
                            phx-click="reenroll_collector"
                            phx-value-id={package.id}
                          >
                            Re-enroll
                          </.ui_button>
                          <.ui_button
                            :if={managed?(package)}
                            variant="ghost"
                            size="xs"
                            navigate={~p"/admin/service-certificates"}
                          >
                            Certificates
                          </.ui_button>
                          <.ui_button
                            :if={
                              !managed?(package) && package.status in [:pending, :ready, :downloaded]
                            }
                            variant="ghost"
                            size="xs"
                            phx-click="revoke_package"
                            phx-value-id={package.id}
                            data-confirm="Are you sure you want to revoke this collector?"
                          >
                            Revoke
                          </.ui_button>
                        </div>
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            <% end %>
          </div>
        </.ui_panel>

        <.ui_panel id="active-grants-panel">
          <:header>
            <div class="flex items-center gap-2">
              <.icon name="hero-key" class="size-4 text-sr-brand" />
              <span class="font-semibold text-sm">
                Active Certificate Grants & NATS Credentials
              </span>
            </div>
            <span class="text-xs text-sr-muted">{length(@grants)} active</span>
          </:header>

          <%= if @grants == [] do %>
            <div class="text-center py-4 text-sm text-sr-muted">
              No active certificate grants or NATS credentials yet.
            </div>
          <% else %>
            <div class="sr-ui-table-shell overflow-x-auto">
              <table class={[ui_table_class(size: "xs"), "w-full"]}>
                <thead>
                  <tr class="text-[11px] uppercase tracking-wide text-sr-muted">
                    <th class="whitespace-nowrap">Grant</th>
                    <th>Subject / User</th>
                    <th class="whitespace-nowrap">Type</th>
                    <th class="whitespace-nowrap">Fingerprint / Key</th>
                    <th class="whitespace-nowrap">Status</th>
                    <th class="whitespace-nowrap">Expires</th>
                  </tr>
                </thead>
                <tbody>
                  <%= for grant <- @grants do %>
                    <tr id={"grant-#{grant.id}"}>
                      <td class="whitespace-nowrap">
                        <.grant_type_badge grant_type={grant.grant_type} />
                      </td>
                      <td class="font-mono text-xs text-sr-ink max-w-[220px]">
                        <div class="truncate" title={grant.name || "-"}>
                          {grant.name || "-"}
                        </div>
                      </td>
                      <td class="whitespace-nowrap">
                        <.collector_type_badge
                          :if={grant.collector_type}
                          type={grant.collector_type}
                          size="xs"
                        />
                        <span :if={!grant.collector_type} class="text-xs text-sr-muted">-</span>
                      </td>
                      <td class="font-mono text-xs text-sr-muted whitespace-nowrap">
                        {format_grant_key(grant)}
                      </td>
                      <td class="whitespace-nowrap">
                        <.status_badge status={grant.status} size="xs" />
                      </td>
                      <td class="text-xs whitespace-nowrap">
                        <%= if grant.expires_at do %>
                          <.user_time
                            id={"admin-collector-grant-#{grant.id}-expires-at"}
                            value={grant.expires_at}
                            timezone={@current_scope.user.timezone || "Etc/UTC"}
                            style={:compact}
                          />
                        <% else %>
                          <span class="text-sr-muted">-</span>
                        <% end %>
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>
          <% end %>
        </.ui_panel>
      </Shell.settings_chrome>

      <.create_modal
        :if={@show_create_modal and @collectors_enabled}
        collector_types={@package_collector_types}
        edge_sites={@edge_sites}
        created_package={@created_package}
        created_install_command={@created_install_command}
        created_install_command_error={@created_install_command_error}
        token_available={is_binary(@created_download_token)}
      />

      <.details_modal
        :if={@show_details_modal}
        package={@selected_package}
        timezone={@current_scope.user.timezone || "Etc/UTC"}
      />
    </Layouts.app>
    """
  end

  defp placement_cell(%{package: %{edge_site: %{id: id, name: name}}} = assigns) do
    assigns = assign(assigns, site_id: id, site_name: name)

    ~H"""
    <.link navigate={~p"/admin/edge-sites/#{@site_id}"} class="text-sr-brand hover:underline">
      {@site_name}
    </.link>
    """
  end

  defp placement_cell(%{package: %{metadata: %{"namespace" => ns} = meta}} = assigns) when is_binary(ns) and ns != "" do
    sa = Map.get(meta, "service_account")
    label = if is_binary(sa) and sa != "", do: "#{ns}/#{sa}", else: ns
    assigns = assign(assigns, :label, label)

    ~H"""
    <span class="font-mono text-xs text-sr-ink">{@label}</span>
    """
  end

  defp placement_cell(%{package: %{site: site}} = assigns) when is_binary(site) and site != "" do
    ~H"""
    <span class="text-sr-ink">{@package.site}</span>
    """
  end

  defp placement_cell(assigns) do
    ~H"""
    <span class="text-sr-muted">SaaS</span>
    """
  end

  defp endpoints_cell(assigns) do
    endpoints = Map.get(assigns.package, :endpoints, []) || []
    ips = Map.get(assigns.package, :ip_addresses, []) || []
    external = Enum.filter(endpoints, &(&1.scope == "external"))
    host = Enum.filter(endpoints, &(&1.scope == "host"))

    primary =
      cond do
        external != [] -> external
        host != [] -> host
        endpoints != [] -> endpoints
        true -> []
      end

    shown = Enum.take(primary, 2)
    extra_count = max(length(primary) - length(shown), 0)

    assigns =
      assigns
      |> assign(:shown, shown)
      |> assign(:extra_count, extra_count)
      |> assign(:ips, ips)

    ~H"""
    <%= cond do %>
      <% @shown != [] -> %>
        <div class="space-y-0.5">
          <div :for={ep <- @shown} class="break-words">
            {format_endpoint_label(ep)}
          </div>
          <div :if={@extra_count > 0} class="text-[11px] text-sr-muted">
            +{@extra_count} more
          </div>
        </div>
      <% @ips != [] -> %>
        <div class="space-y-0.5">
          <div :for={ip <- Enum.take(@ips, 2)} class="break-words">{ip}</div>
          <div :if={length(@ips) > 2} class="text-[11px] text-sr-muted">
            +{length(@ips) - 2} more
          </div>
        </div>
      <% true -> %>
        <span class="text-sr-muted">-</span>
    <% end %>
    """
  end

  defp format_endpoint_label(%{address: addr, protocol: proto}) when is_binary(proto) and proto != "" do
    "#{addr}/#{String.upcase(proto)}"
  end

  defp format_endpoint_label(%{address: addr}), do: addr

  defp account_status_card(assigns) do
    variant =
      case assigns.account_status do
        :ready -> "success"
        :error -> "error"
        _ -> "warning"
      end

    assigns = assign(assigns, :variant, variant)

    ~H"""
    <div class={ui_alert_class(@variant)}>
      <div class="flex items-center gap-3">
        <%= case @account_status do %>
          <% :ready -> %>
            <.icon name="hero-check-circle" class="size-6 text-success" />
            <div>
              <div class="font-semibold">NATS Ready</div>
              <div class="text-xs text-sr-muted font-mono">
                {@nats_url || "Cluster NATS is available for collector enrollment."}
              </div>
              <div :if={@account_public_key} class="text-xs text-sr-muted font-mono">
                {@account_public_key}
              </div>
            </div>
          <% :error -> %>
            <.icon name="hero-exclamation-triangle" class="size-6 text-error" />
            <div>
              <div class="font-semibold">NATS Error</div>
              <div class="text-xs text-sr-muted">
                Collector enrollment cannot reach NATS. Check this deployment's NATS_URL.
              </div>
            </div>
          <% _ -> %>
            <.icon name="hero-exclamation-triangle" class="size-6 text-warning" />
            <div>
              <div class="font-semibold">NATS Not Configured</div>
              <div class="text-xs text-sr-muted">
                This deployment has no NATS URL, so collectors cannot be enrolled.
              </div>
            </div>
        <% end %>
      </div>
    </div>
    """
  end

  defp grant_type_badge(assigns) do
    {label, variant} =
      case assigns.grant_type do
        :certificate -> {"Certificate", "primary"}
        :nats_jwt -> {"NATS JWT", "info"}
        other -> {to_string(other), "ghost"}
      end

    assigns = assign(assigns, label: label, variant: variant)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@label}</.ui_badge>
    """
  end

  defp format_grant_key(%{fingerprint: fp}) when is_binary(fp) and fp != "" do
    "sha256:#{String.slice(fp, 0, 16)}..."
  end

  defp format_grant_key(%{user_public_key: key}) when is_binary(key) and key != "" do
    "#{String.slice(key, 0, 16)}..."
  end

  defp format_grant_key(_), do: "-"

  defp revoked?(package) do
    package.status == :revoked || package.deployment_status == "revoked" || package.blocked == true
  end

  defp status_badge(assigns) do
    size = assigns[:size] || "sm"
    status = assigns.status

    variant =
      case status do
        :pending -> "warning"
        :enrolling -> "warning"
        :provisioning -> "info"
        :active -> "success"
        :connected -> "success"
        :ready -> "success"
        :downloaded -> "success"
        :installed -> "success"
        :stale -> "warning"
        :revoked -> "error"
        :failed -> "error"
        _ -> "ghost"
      end

    assigns = assigns |> assign(:variant, variant) |> assign(:size, size)

    ~H"""
    <.ui_badge variant={@variant} size={@size}>{@status}</.ui_badge>
    """
  end
end
