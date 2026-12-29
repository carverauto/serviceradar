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
              Manage NATS-connected data collectors for your account.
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
              <div class="text-sm font-semibold">Collector Packages</div>
              <p class="text-xs text-sr-muted">
                {@packages |> length()} package(s)
              </p>
            </div>
            <div class="flex gap-2">
              <select
                name="status"
                class={ui_field_class(size: "sm")}
                phx-change="filter"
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
                    Create a new collector package to start sending data.
                  <% else %>
                    NATS is not configured for this deployment, so collector packages cannot be created yet.
                  <% end %>
                </p>
              </div>
            <% else %>
              <table class={ui_table_class(size: "sm")}>
                <thead>
                  <tr class="text-xs uppercase tracking-wide text-sr-muted">
                    <th>Collector</th>
                    <th>Type</th>
                    <th>Deployment</th>
                    <th>Site</th>
                    <th>Edge Site</th>
                    <th>Created</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  <%= for package <- @packages do %>
                    <tr id={"collector-#{package.id}"} class="hover:bg-sr-subtle/30">
                      <td>
                        <div class="font-medium font-mono text-xs">{package.user_name}</div>
                        <div class="text-xs text-sr-muted">
                          {String.slice(package.id, 0, 8)}...
                        </div>
                      </td>
                      <td>
                        <.collector_type_badge type={package.collector_type} />
                      </td>
                      <td>
                        <.deployment_badge record={package} />
                      </td>
                      <td class="text-xs">{package.site || "-"}</td>
                      <td class="text-xs">
                        <%= if package.edge_site do %>
                          <.link
                            navigate={~p"/admin/edge-sites/#{package.edge_site.id}"}
                            class="text-sr-brand hover:underline"
                          >
                            {package.edge_site.name}
                          </.link>
                        <% else %>
                          <span class="text-sr-muted">SaaS</span>
                        <% end %>
                      </td>
                      <td class="text-xs text-sr-muted">
                        <.user_time
                          id={"admin-collector-package-#{package.id}-inserted-at"}
                          value={package.inserted_at}
                          timezone={@current_scope.user.timezone || "Etc/UTC"}
                          style={:compact}
                        />
                      </td>
                      <td>
                        <div class="flex gap-1">
                          <.ui_button
                            variant="ghost"
                            size="xs"
                            navigate={~p"/admin/collectors/#{package.id}"}
                          >
                            View
                          </.ui_button>
                          <.ui_button
                            :if={managed?(package)}
                            variant="ghost"
                            size="xs"
                            navigate={~p"/admin/service-certificates"}
                          >Certificates</.ui_button>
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

        <.ui_panel>
          <:header>
            <div class="flex items-center gap-2">
              <.icon name="hero-key" class="size-4 text-secondary" />
              <span class="font-semibold text-sm">NATS Credentials</span>
            </div>
          </:header>

          <%= if @credentials == [] do %>
            <div class="text-center py-4 text-sm text-sr-muted">
              No credentials issued yet.
            </div>
          <% else %>
            <div class="sr-ui-table-shell">
              <table class={ui_table_class(size: "xs")}>
                <thead>
                  <tr class="text-[11px] uppercase tracking-wide text-sr-muted">
                    <th>User</th>
                    <th>Type</th>
                    <th>Status</th>
                    <th>Issued</th>
                    <th>Expires</th>
                  </tr>
                </thead>
                <tbody>
                  <%= for cred <- @credentials do %>
                    <tr>
                      <td class="font-mono text-xs">{cred.user_name}</td>
                      <td>
                        <.collector_type_badge type={cred.collector_type} size="xs" />
                      </td>
                      <td>
                        <.status_badge status={cred.status} size="xs" />
                      </td>
                      <td class="text-xs">
                        <.user_time
                          id={"admin-collector-credential-#{cred.id}-issued-at"}
                          value={cred.issued_at}
                          timezone={@current_scope.user.timezone || "Etc/UTC"}
                          style={:compact}
                        />
                      </td>
                      <td class="text-xs">
                        <.user_time
                          id={"admin-collector-credential-#{cred.id}-expires-at"}
                          value={cred.expires_at}
                          timezone={@current_scope.user.timezone || "Etc/UTC"}
                          style={:compact}
                        />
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
        collector_types={@collector_types}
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

  defp status_badge(assigns) do
    size = assigns[:size] || "sm"
    status = assigns.status

    variant =
      case status do
        :pending -> "warning"
        :provisioning -> "info"
        :ready -> "success"
        :downloaded -> "success"
        :installed -> "success"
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
