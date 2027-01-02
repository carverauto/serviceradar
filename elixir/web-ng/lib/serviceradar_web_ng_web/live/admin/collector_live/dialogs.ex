defmodule ServiceRadarWebNGWeb.Admin.CollectorLive.Dialogs do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.ManagedDeploymentComponents

  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.Configuration

  def create_modal(assigns) do
    assigns = assign_new(assigns, :created_install_command_error, fn -> nil end)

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
                      sudo apt install {collector_service_name(@created_package.collector_type)}<br /><br />
                      # RHEL/CentOS<br />
                      sudo dnf install {collector_service_name(@created_package.collector_type)}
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

        <form id="create-collector-form" phx-submit="create_package" class="mt-4 space-y-4">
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
    instances = Map.get(assigns.package, :instances, []) || []
    endpoints = Map.get(assigns.package, :endpoints, []) || []
    ip_addresses = Map.get(assigns.package, :ip_addresses, []) || []

    revoked? =
      assigns.package.status == :revoked || assigns.package.deployment_status == "revoked" ||
        assigns.package.blocked == true

    assigns =
      assigns
      |> assign(:instances, instances)
      |> assign(:endpoints, endpoints)
      |> assign(:ip_addresses, ip_addresses)
      |> assign(:revoked?, revoked?)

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
            <div class="text-xs uppercase tracking-wide text-sr-muted">Deployment Mode</div>
            <.deployment_mode_badge mode={@package.deployment_mode} />
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Attestation Mode</div>
            <span class="font-mono text-xs text-sr-ink">{@package.attestation_mode}</span>
          </div>
          <div>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Certificate Status</div>
            <span class="text-sm text-sr-ink">{@package.certificate_status}</span>
          </div>
          <div :if={@package.generation}>
            <div class="text-xs uppercase tracking-wide text-sr-muted">Generation</div>
            <span class="font-mono text-sm text-sr-ink">{@package.generation}</span>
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

        <div :if={@package.workload_identity}>
          <div class="text-xs uppercase tracking-wide text-sr-muted mb-1">Workload Identity</div>
          <code class="text-xs font-mono bg-sr-subtle p-2 rounded block break-all">
            {@package.workload_identity}
          </code>
        </div>

        <div>
          <div class="text-xs uppercase tracking-wide text-sr-muted mb-1">Collector ID</div>
          <code class="text-xs font-mono bg-sr-subtle p-2 rounded block break-all">{@package.id}</code>
        </div>

        <div id="collector-endpoints-section" class="space-y-2">
          <div class="text-xs uppercase tracking-wide text-sr-muted">
            Endpoints & IP Addresses
          </div>

          <%= if @endpoints == [] and @ip_addresses == [] do %>
            <div class="rounded-lg border border-dashed border-sr-line p-3 text-xs text-sr-muted">
              No listener endpoints or IP addresses discovered.
            </div>
          <% else %>
            <div class="rounded-lg border border-sr-line bg-sr-subtle/40 p-3 space-y-2">
              <div :if={@endpoints != []} class="space-y-1">
                <div
                  :for={ep <- @endpoints}
                  class="flex flex-wrap items-center justify-between gap-2 text-xs font-mono"
                >
                  <span class="text-sr-ink">{format_endpoint_detail(ep)}</span>
                  <span class="flex items-center gap-1.5 text-[11px] font-sans text-sr-muted">
                    <.endpoint_scope_badge scope={ep.scope} />
                    <span :if={ep.service_name} class="font-mono">{ep.service_name}</span>
                  </span>
                </div>
              </div>
              <div
                :if={@ip_addresses != []}
                class="flex flex-wrap items-center gap-1.5 pt-1 border-t border-sr-line/60"
              >
                <span class="text-[11px] uppercase tracking-wide text-sr-muted">IPs:</span>
                <span
                  :for={ip <- @ip_addresses}
                  class="font-mono text-xs bg-sr-surface border border-sr-line px-1.5 py-0.5 rounded text-sr-ink"
                >
                  {ip}
                </span>
              </div>
            </div>
          <% end %>
        </div>

        <div id="collector-instances-section" class="space-y-2">
          <div class="flex items-center justify-between">
            <div class="text-xs uppercase tracking-wide text-sr-muted">
              Instances ({length(@instances)})
            </div>
          </div>

          <%= if @instances == [] do %>
            <div class="rounded-lg border border-dashed border-sr-line p-3 text-xs text-sr-muted">
              No enrolled runtime instances recorded.
            </div>
          <% else %>
            <div class="overflow-x-auto rounded-lg border border-sr-line">
              <table class={ui_table_class(size: "xs")}>
                <thead>
                  <tr class="text-[11px] uppercase tracking-wide text-sr-muted">
                    <th>Workload</th>
                    <th>Node / IP</th>
                    <th>Status</th>
                    <th>Fingerprint</th>
                    <th>Expires</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  <%= for inst <- @instances do %>
                    <tr id={"collector-instance-#{inst.instance_id}"}>
                      <td class="font-mono text-xs text-sr-ink">{inst.workload_name}</td>
                      <td class="text-xs text-sr-muted">
                        <div>{inst.node_name || "-"}</div>
                        <div :if={inst.pod_ip} class="font-mono text-[11px] text-sr-ink">
                          Pod: {inst.pod_ip}
                        </div>
                        <div :if={inst.host_ip} class="font-mono text-[11px] text-sr-muted">
                          Host: {inst.host_ip}
                        </div>
                      </td>
                      <td>
                        <.instance_status_badge status={inst.status} />
                      </td>
                      <td class="font-mono text-xs text-sr-muted">
                        <%= if inst.current_certificate_fingerprint do %>
                          {String.slice(inst.current_certificate_fingerprint, 0, 12)}...
                        <% else %>
                          -
                        <% end %>
                      </td>
                      <td class="text-xs">
                        <%= if inst.certificate_expires_at do %>
                          <.user_time
                            id={"admin-collector-instance-#{inst.id}-expires-at"}
                            value={inst.certificate_expires_at}
                            timezone={@timezone}
                            style={:compact}
                          />
                        <% else %>
                          <span class="text-sr-muted">-</span>
                        <% end %>
                      </td>
                      <td class="text-right">
                        <.ui_button
                          :if={inst.status not in [:revoked, :terminated]}
                          type="button"
                          size="xs"
                          variant="ghost"
                          phx-click="revoke_instance"
                          phx-value-collector_id={@package.id}
                          phx-value-instance_id={inst.instance_id}
                          data-confirm="Revoke this collector instance?"
                        >
                          Revoke
                        </.ui_button>
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>
          <% end %>
        </div>

        <.managed_deployment_details record={@package} />

        <%= if @package.error_message && !managed?(@package) do %>
          <div class={ui_alert_class(variant: "error", class: "text-sm")}>
            <.icon name="hero-exclamation-triangle" class="size-4" />
            {@package.error_message}
          </div>
        <% end %>
      </div>

      <div class="flex justify-end gap-2 pt-3">
        <.ui_button
          :if={@revoked? && @package.component_id}
          type="button"
          phx-click="reenroll_collector"
          phx-value-id={@package.id}
          size="sm"
          variant="primary"
        >
          Re-enroll
        </.ui_button>
        <.ui_button
          :if={!@revoked?}
          type="button"
          phx-click="revoke_package"
          phx-value-id={@package.id}
          data-confirm="Are you sure you want to revoke this collector and all active instances?"
          size="sm"
          variant="warning"
        >
          Revoke
        </.ui_button>
        <.ui_button type="button" phx-click="close_details_modal" size="sm" variant="neutral">
          Close
        </.ui_button>
      </div>
    </.ui_modal>
    """
  end

  attr :mode, :atom, required: true

  def deployment_mode_badge(assigns) do
    {label, variant} =
      case assigns.mode do
        :kubernetes -> {"Kubernetes", "info"}
        :docker_compose -> {"Docker Compose", "primary"}
        :edge_host -> {"Edge Host", "ghost"}
        :edge_leaf -> {"Edge Leaf", "accent"}
        other -> {to_string(other), "ghost"}
      end

    assigns = assign(assigns, label: label, variant: variant)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@label}</.ui_badge>
    """
  end

  attr :status, :atom, required: true

  defp instance_status_badge(assigns) do
    variant =
      case assigns.status do
        :connected -> "success"
        :enrolling -> "warning"
        :stale -> "warning"
        :revoked -> "error"
        _ -> "ghost"
      end

    assigns = assign(assigns, :variant, variant)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@status}</.ui_badge>
    """
  end

  def collector_type_badge(assigns) do
    size = assigns[:size] || "sm"
    type = assigns.type

    {label, variant} =
      case type do
        :log_collector -> {"Log Collector", "primary"}
        :flowgger -> {"Syslog", "info"}
        :otel -> {"OTel", "primary"}
        :flow_collector -> {"Flow Collector", "accent"}
        :netflow -> {"NetFlow", "accent"}
        :sflow -> {"sFlow", "accent"}
        :trapd -> {"SNMP", "secondary"}
        :bmp -> {"BMP", "info"}
        :gnmi -> {"gNMI", "info"}
        :k8s_inventory -> {"K8s Inventory", "ghost"}
        :trivy_sidecar -> {"Trivy", "warning"}
        :falcosidekick -> {"Falco", "error"}
        _ -> {to_string(type), "ghost"}
      end

    assigns = assigns |> assign(:label, label) |> assign(:variant, variant) |> assign(:size, size)

    ~H"""
    <.ui_badge variant={@variant} size={@size}>{@label}</.ui_badge>
    """
  end

  defp format_endpoint_detail(%{address: addr, protocol: proto}) when is_binary(proto) and proto != "" do
    "#{addr}/#{String.upcase(proto)}"
  end

  defp format_endpoint_detail(%{address: addr}), do: addr

  attr :scope, :string, required: true

  defp endpoint_scope_badge(assigns) do
    variant =
      case assigns.scope do
        "external" -> "success"
        "cluster" -> "info"
        "host" -> "primary"
        _ -> "ghost"
      end

    assigns = assign(assigns, :variant, variant)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@scope}</.ui_badge>
    """
  end

  defp collector_service_name(type) when type in [:flowgger, :otel, :netflow, :sflow, :trapd] do
    Configuration.service_name(type)
  end

  defp collector_service_name(:log_collector), do: "serviceradar-log-collector"
  defp collector_service_name(:flow_collector), do: "serviceradar-flow-collector"
  defp collector_service_name(:bmp), do: "serviceradar-bmp-collector"
  defp collector_service_name(:gnmi), do: "serviceradar-gnmi-collector"
  defp collector_service_name(:k8s_inventory), do: "serviceradar-k8s-inventory"
  defp collector_service_name(:trivy_sidecar), do: "serviceradar-trivy-sidecar"
  defp collector_service_name(other), do: "serviceradar-#{other}"
end
