defmodule ServiceRadarWebNGWeb.Admin.CollectorLive.Dialogs do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.ManagedDeploymentComponents

  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.Configuration

  def create_modal(assigns) do
    ~H"""
    <.ui_modal id="create_modal" on_cancel="close_create_modal">
      <%= if @created_package do %>
        <div class="text-center">
          <div class="inline-flex items-center justify-center w-16 h-16 rounded-full bg-success/10 mb-4">
            <.icon name="hero-check-circle" class="size-10 text-success" />
          </div>
          <h3 class="text-xl font-bold">Collector Created</h3>
          <p class="text-sm text-sr-muted mt-1">
            Your collector package is being provisioned.
          </p>
        </div>

        <div class="mt-6 space-y-4">
          <div class="grid grid-cols-2 gap-4 text-sm">
            <div>
              <div class="text-xs uppercase tracking-wide text-sr-muted">User Name</div>
              <code class="font-mono text-xs">{@created_package.user_name}</code>
            </div>
            <div>
              <div class="text-xs uppercase tracking-wide text-sr-muted">Type</div>
              <span>{@created_package.collector_type}</span>
            </div>
          </div>

          <%= cond do %>
            <% @created_install_command -> %>
              <div class="space-y-3">
                <div class="text-sm font-medium">Enrollment Instructions</div>

                <div class="bg-sr-subtle rounded-lg p-3">
                  <div class="text-xs uppercase tracking-wide text-sr-muted mb-2">
                    <%= if @created_package.collector_type == :falcosidekick do %>
                      Step 1: Download and deploy the bundle
                    <% else %>
                      Step 1: Install the collector
                    <% end %>
                  </div>
                  <%= if @created_package.collector_type == :falcosidekick do %>
                    <div class="text-xs text-sr-muted">
                      This collector deploys through Helm and reuses the namespace's
                      `serviceradar-runtime-certs` secret.
                    </div>
                  <% else %>
                    <p class="text-xs text-sr-muted mb-2">
                      Use the current srctl from your ServiceRadar agent or the standalone
                      serviceradar-cli package. If you have an agent, update it to get the latest srctl.
                    </p>
                    <code class="text-xs">
                      # Debian/Ubuntu<br />
                      sudo apt install {Configuration.service_name(@created_package.collector_type)}<br /><br />
                      # RHEL/CentOS<br />
                      sudo dnf install {Configuration.service_name(@created_package.collector_type)}
                    </code>
                  <% end %>
                </div>

                <div class="bg-sr-subtle rounded-lg p-3">
                  <div class="flex items-center justify-between mb-2">
                    <div class="text-xs uppercase tracking-wide text-sr-muted">
                      <%= if @created_package.collector_type == :falcosidekick do %>
                        Step 2: Run the bundle command
                      <% else %>
                        Step 2: Run the enrollment command
                      <% end %>
                    </div>
                    <.ui_button
                      type="button"
                      phx-click="copy_command"
                      size="xs"
                      variant="ghost"
                    >
                      <.icon name="hero-clipboard-document" class="size-3" /> Copy command
                    </.ui_button>
                  </div>
                  <p :if={@created_package.collector_type != :falcosidekick} class="text-xs mb-2">
                    Back up the current configuration, credentials and keys. This command replaces
                    existing files and restarts the collector.
                  </p>
                  <code class="font-mono text-xs break-all bg-sr-control p-2 rounded block">
                    {@created_install_command}
                  </code>
                </div>
              </div>
            <% @created_install_command_error -> %>
              <div class={ui_alert_class(variant: "error", class: "text-xs")}>
                <.icon name="hero-exclamation-triangle" class="size-4" />
                <span>
                  <strong>Installation command unavailable.</strong> {@created_install_command_error}
                </span>
              </div>
            <% true -> %>
              <div class={ui_alert_class(variant: "info", class: "text-xs")}>
                <.icon name="hero-information-circle" class="size-4" />
                <span>
                  Credentials are being generated. Check back in a moment to download.
                </span>
              </div>
          <% end %>

          <div :if={@token_available} class={ui_alert_class(variant: "warning", class: "text-xs")}>
            <.icon name="hero-exclamation-triangle" class="size-4" />
            <span>
              Copy the single-use token before closing this dialog. It expires in 24 hours.
              <span :if={@created_install_command}>Paste it when prompted.</span>
              <.ui_button type="button" phx-click="copy_token" size="xs" variant="ghost">
                <.icon name="hero-clipboard-document" class="size-3" /> Copy token
              </.ui_button>
            </span>
          </div>
        </div>

        <div class="sr-ui-modal-action">
          <.ui_button type="button" phx-click="close_create_modal" size="sm" variant="primary">
            Done
          </.ui_button>
        </div>
      <% else %>
        <h3 class="text-lg font-bold">Create Collector Package</h3>
        <p class="py-2 text-sm text-sr-muted">
          Create a new NATS-connected collector for sending data to the platform.
        </p>

        <form phx-submit="create_package" class="mt-4 space-y-4">
          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Collector Type</span>
            </label>
            <select name="collector_type" class={ui_field_class(class: "w-full")} required>
              <%= for {label, value} <- @collector_types do %>
                <option value={value}>{label}</option>
              <% end %>
            </select>
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Site (optional)</span>
            </label>
            <input
              type="text"
              name="site"
              class={ui_field_class(class: "w-full")}
              placeholder="e.g., datacenter-1, office-nyc"
            />
            <label class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">
                Deployment location for this collector
              </span>
            </label>
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Hostname (optional)</span>
            </label>
            <input
              type="text"
              name="hostname"
              class={ui_field_class(class: "w-full")}
              placeholder="e.g., collector-01.example.com"
            />
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Edge Site (optional)</span>
            </label>
            <select name="edge_site_id" class={ui_field_class(class: "w-full")}>
              <option value="">Connect to SaaS (default)</option>
              <%= for site <- @edge_sites do %>
                <option value={site.id}>{site.name} ({site.slug})</option>
              <% end %>
            </select>
            <label class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">
                Connect to a local NATS leaf server for low latency
              </span>
            </label>
          </div>

          <div class="sr-ui-modal-action">
            <.ui_button type="button" phx-click="close_create_modal" size="sm" variant="neutral">
              Cancel
            </.ui_button>
            <.ui_button type="submit" size="sm" variant="primary">Create Collector</.ui_button>
          </div>
        </form>
      <% end %>
    </.ui_modal>
    """
  end

  attr :package, :map, required: true
  attr :timezone, :string, required: true

  def details_modal(assigns) do
    ~H"""
    <.ui_modal id="details_modal" on_cancel="close_details_modal">
      <:title>Collector Details</:title>

      <div class="mt-4 space-y-4">
        <div class="grid grid-cols-2 gap-4">
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">User Name</div>
            <code class="font-mono text-sm">{@package.user_name}</code>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Status</div>
            <.deployment_badge record={@package} />
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Type</div>
            <.collector_type_badge type={@package.collector_type} />
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Site</div>
            <span class="text-sm">{@package.site || "-"}</span>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Hostname</div>
            <span class="text-sm">{@package.hostname || "-"}</span>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Created</div>
            <.user_time
              id={"admin-collector-package-#{@package.id}-detail-inserted-at"}
              value={@package.inserted_at}
              timezone={@timezone}
              style={:compact}
              class="text-sm"
            />
          </div>
        </div>

        <div>
          <div class="text-xs uppercase tracking-wide text-sr-muted mb-1">Package ID</div>
          <code class="text-sm font-mono bg-sr-subtle p-2 rounded block">{@package.id}</code>
        </div>

        <.managed_deployment_details record={@package} />

        <%= if @package.error_message && !managed?(@package) do %>
          <div class={ui_alert_class(variant: "error", class: "text-sm")}>
            <.icon name="hero-exclamation-triangle" class="size-4" />
            {@package.error_message}
          </div>
        <% end %>
      </div>

      <div class="flex justify-end gap-2 pt-1">
        <%= if !managed?(@package) && @package.status in [:pending, :ready, :downloaded] do %>
          <.ui_button
            type="button"
            phx-click="revoke_package"
            phx-value-id={@package.id}
            data-confirm="Are you sure you want to revoke this collector?"
            size="sm"
            variant="warning"
          >
            Revoke
          </.ui_button>
        <% end %>
        <.ui_button type="button" phx-click="close_details_modal" size="sm" variant="neutral">
          Close
        </.ui_button>
      </div>
    </.ui_modal>
    """
  end

  def collector_type_badge(assigns) do
    size = assigns[:size] || "sm"
    type = assigns.type

    {label, variant} =
      case type do
        :flowgger -> {"Syslog", "info"}
        :trapd -> {"SNMP", "secondary"}
        :netflow -> {"NetFlow", "accent"}
        :sflow -> {"sFlow", "accent"}
        :otel -> {"OTel", "primary"}
        :falcosidekick -> {"Falco", "error"}
        _ -> {to_string(type), "ghost"}
      end

    assigns = assigns |> assign(:label, label) |> assign(:variant, variant) |> assign(:size, size)

    ~H"""
    <.ui_badge variant={@variant} size={@size}>{@label}</.ui_badge>
    """
  end
end
