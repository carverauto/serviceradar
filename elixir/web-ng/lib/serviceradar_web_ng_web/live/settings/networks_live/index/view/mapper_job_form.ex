defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.MapperJobForm do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperForms
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperOptions

  alias Phoenix.HTML.Form

  attr :form, :any, required: true
  attr :seeds_text, :string, default: ""
  attr :seed_preview, :any, default: nil
  attr :agents, :list, default: []
  attr :unifi_form, :any, required: true
  attr :unifi_present, :boolean, default: false
  attr :mikrotik, :map, default: %{}
  attr :unifi_credential_options, :list, default: []
  attr :snmp_credential_options, :list, default: []

  def render(assigns) do
    # Get current values for conditional rendering
    discovery_mode = Form.input_value(assigns.form, :discovery_mode) || "snmp_api"
    partition = Form.input_value(assigns.form, :partition) || "default"
    current_agent_id = Form.input_value(assigns.form, :agent_id) || ""

    agent_options = mapper_agent_options(assigns.agents, partition, current_agent_id)

    assigns =
      assigns
      |> assign(:unifi_form, assigns.unifi_form || empty_unifi_form())
      |> assign(:mikrotik, normalize_mikrotik_fields(assigns.mikrotik))
      |> assign(:discovery_mode, discovery_mode)
      |> assign(:show_api, discovery_mode in ["api", "snmp_api"])
      |> assign(:show_snmp, discovery_mode in ["snmp", "snmp_api"])
      |> assign(
        :snmp_credential_missing,
        (Form.input_value(assigns.form, :snmp_credential_secret_id) || "") in ["", nil]
      )
      |> assign(:agent_options, agent_options)

    ~H"""
    <.form
      for={@form}
      id="mapper-job-form"
      phx-submit="save_mapper_job"
      phx-change="mapper_form_change"
      class="space-y-6"
    >
      <div class="grid gap-4 md:grid-cols-2">
        <.input field={@form[:name]} type="text" label="Job Name" required />
        <.input field={@form[:enabled]} type="checkbox" label="Enabled" />
        <.input field={@form[:description]} type="text" label="Description" />
        <.input field={@form[:interval]} type="text" label="Interval (e.g. 15m, 2h)" required />
        <.input field={@form[:partition]} type="text" label="Partition" required />
        <.input
          field={@form[:agent_id]}
          type="select"
          label="Collector agent"
          options={@agent_options}
          prompt="Any agent in partition"
        />
        <.input
          field={@form[:discovery_mode]}
          type="select"
          label="Discovery Mode"
          options={[
            {"API & SNMP", "snmp_api"},
            {"SNMP Only", "snmp"},
            {"API Only", "api"}
          ]}
        />
        <.input
          field={@form[:discovery_type]}
          type="select"
          label="Discovery Type"
          options={[
            {"Full", "full"},
            {"Basic", "basic"},
            {"Interfaces", "interfaces"},
            {"Topology", "topology"}
          ]}
        />
        <.input field={@form[:concurrency]} type="number" label="Concurrency" />
        <.input field={@form[:timeout]} type="text" label="Timeout (e.g. 30s)" />
        <.input field={@form[:retries]} type="number" label="Retries" />
      </div>

      <div :if={@show_snmp} class="space-y-2">
        <.input
          field={@form[:snmp_credential_secret_id]}
          type="select"
          label="SNMP Credential"
          options={@snmp_credential_options}
          prompt="No SNMP credential"
        />
        <p class="text-xs text-sr-muted">
          Used for every address without its own device credential, including
          seeds and newly found neighbours.
          <.link navigate={~p"/settings/networks/credentials"} class="link">
            Manage credentials
          </.link>
        </p>
        <div
          :if={@snmp_credential_missing}
          id="mapper-job-snmp-credential-warning"
          class="rounded-lg border border-warning/40 bg-warning/10 p-3 text-xs"
        >
          No SNMP credential: only devices with their own SNMP credential are
          probed. Seeds and neighbours without one are skipped.
        </div>
      </div>

      <section
        aria-labelledby="mapper-targets-heading"
        class="min-w-0 space-y-4 rounded-xl border border-sr-line p-4"
      >
        <div class="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h3 id="mapper-targets-heading" class="text-sm font-semibold">Discovery targets</h3>
            <p class="mt-1 text-xs text-sr-muted">
              Use either source or combine both. Each run starts with the distinct seeds in this partition.
            </p>
          </div>
          <.ui_button
            id="preview-mapper-seeds"
            type="button"
            variant="outline"
            phx-click="preview_mapper_seeds"
            disabled={match?({:loading, _}, @seed_preview)}
          >
            <.icon name="hero-magnifying-glass" class="size-4" /> Preview targets
          </.ui_button>
        </div>
        <div class="grid min-w-0 gap-4 lg:grid-cols-2">
          <div class="min-w-0">
            <.input
              id="mapper-manual-seeds"
              name="seeds"
              type="textarea"
              value={@seeds_text}
              label="Manual seeds"
              rows="3"
              placeholder="192.0.2.8\n198.51.100.0/28"
            />
            <p class="mt-1 text-xs text-sr-muted">
              Separate IPs or networks with commas or line breaks. The collector skips hostnames.
            </p>
          </div>
          <div class="min-w-0">
            <.input
              field={@form[:seed_query]}
              type="textarea"
              label="SRQL query"
              rows="3"
              placeholder="in:agents status:connected"
              spellcheck="false"
            />
            <p class="mt-1 text-xs text-sr-muted">
              Core refreshes <code>in:devices</code> or <code>in:agents</code> before each run.
              Agents select their linked hosts. The collector stays the same.
            </p>
          </div>
        </div>
        <div id="mapper-seed-preview" aria-live="polite" aria-atomic="true" class="min-w-0 text-sm">
          <%= case @seed_preview do %>
            <% {:loading, _} -> %>
              <p class="flex items-center gap-2 text-sr-muted">
                <span class="loading loading-spinner loading-xs"></span> Checking inventory…
              </p>
            <% {:error, message} -> %>
              <p role="alert" class="break-words text-error">{message}</p>
            <% {:ok, preview} -> %>
              <div class="space-y-3 border-t border-sr-line pt-3">
                <div class="flex flex-wrap items-baseline gap-x-4 gap-y-1 text-xs text-sr-muted">
                  <strong class="text-sm text-sr-ink">
                    {preview.total} {if preview.total == 1, do: "seed", else: "seeds"}
                  </strong>
                  <span>{preview.manual} manual</span>
                  <span>{preview.matched} matched by SRQL</span>
                  <span>{preview.duplicates} {if preview.duplicates == 1,
                    do: "duplicate",
                    else: "duplicates"}</span>
                  <span>{Enum.sum(Map.values(preview.skipped))} skipped</span>
                </div>
                <p :if={preview.total == 0} class="text-sm">
                  No eligible targets. With this query, an empty list skips the run.
                </p>
                <ul
                  :if={preview.sample != []}
                  class="flex min-w-0 flex-wrap gap-2"
                  aria-label="Sample seeds"
                >
                  <li
                    :for={seed <- preview.sample}
                    class="max-w-full break-all rounded-md bg-sr-surface px-2 py-1 font-mono text-xs"
                  >
                    {seed}
                  </li>
                </ul>
                <p :if={length(preview.sample) < preview.total} class="text-xs text-sr-muted">
                  Showing the first {length(preview.sample)} seeds.
                </p>
                <ul :if={map_size(preview.skipped) > 0} class="space-y-1 text-xs">
                  <li :for={{reason, count} <- Enum.sort(preview.skipped)}>
                    {count} &middot; {skip_reason(reason)}
                  </li>
                </ul>
                <p class="text-xs text-sr-muted">
                  Counts are before network expansion and recursive discovery. Preview does not start a scan.
                </p>
              </div>
            <% nil -> %>
          <% end %>
        </div>
      </section>

      <div :if={@show_api} class="rounded-xl border border-sr-line p-4 space-y-4">
        <div class="grid gap-4 xl:grid-cols-2">
          <div class="rounded-lg border border-sr-line/80 bg-sr-surface p-4 space-y-4">
            <div class="flex items-center justify-between">
              <div>
                <h3 class="text-sm font-semibold">UniFi Controller</h3>
                <p class="text-xs text-sr-muted">API discovery integration.</p>
              </div>
              <span class="text-xs text-sr-muted">
                <%= if @unifi_present do %>
                  API key stored
                <% else %>
                  Use Credentials and Rules
                <% end %>
              </span>
            </div>
            <div class="grid gap-4 md:grid-cols-2">
              <.input field={@unifi_form[:name]} type="text" label="Controller Name" />
              <.input
                field={@unifi_form[:base_url]}
                type="text"
                label="Controller URL"
                placeholder="https://controller:8443 or https://controller:8443/proxy/network/integration/v1"
              />
              <div class="space-y-2">
                <.input
                  field={@unifi_form[:credential_secret_id]}
                  type="select"
                  label="UniFi Network credential"
                  options={@unifi_credential_options}
                  prompt={
                    if @unifi_present, do: "Use rules, then stored key", else: "Use credential rules"
                  }
                />
                <p class="text-xs text-sr-muted">
                  A selected credential overrides agent rules.
                  <.link navigate={~p"/settings/networks/credentials"} class="link">
                    Manage UniFi Network keys and rules
                  </.link>
                </p>
              </div>
              <.input
                field={@unifi_form[:insecure_skip_verify]}
                type="checkbox"
                label="Skip TLS Verification"
              />
            </div>
          </div>

          <div class="rounded-lg border border-sr-line/80 bg-sr-surface p-4 space-y-4">
            <div class="flex items-center justify-between">
              <div>
                <h3 class="text-sm font-semibold">MikroTik RouterOS</h3>
                <p class="text-xs text-sr-muted">RouterOS REST API discovery integration.</p>
              </div>
              <span class="text-xs text-sr-muted">
                <%= if @mikrotik.password_present do %>
                  Password stored
                <% else %>
                  No password saved
                <% end %>
              </span>
            </div>
            <div class="grid gap-4 md:grid-cols-2">
              <.input
                type="text"
                name="mikrotik[name]"
                value={@mikrotik.name}
                label="Source Name"
              />
              <.input
                type="text"
                name="mikrotik[base_url]"
                value={@mikrotik.base_url}
                label="RouterOS URL"
                placeholder="https://router/rest"
              />
              <.input
                type="text"
                name="mikrotik[username]"
                value={@mikrotik.username}
                label="Username"
              />
              <.input
                type="password"
                name="mikrotik[password]"
                value=""
                label="Password"
                placeholder={if(@mikrotik.password_present, do: "stored", else: "required")}
              />
              <.input
                type="checkbox"
                name="mikrotik[insecure_skip_verify]"
                checked={@mikrotik.insecure_skip_verify}
                label="Skip TLS Verification"
              />
            </div>
          </div>
        </div>
      </div>

      <div class="flex items-center gap-2">
        <.ui_button type="submit" variant="primary">Save Discovery Job</.ui_button>
        <.link navigate={~p"/settings/networks/discovery"}>
          <.ui_button variant="ghost">Cancel</.ui_button>
        </.link>
      </div>
    </.form>
    """
  end

  defp skip_reason(:unlinked), do: "Agent has no linked host"
  defp skip_reason(:superseded), do: "Agent has been replaced"
  defp skip_reason(:missing_agent), do: "Agent no longer in inventory"
  defp skip_reason(:missing_device), do: "Device no longer in inventory"
  defp skip_reason(:other_partition), do: "Device belongs to another partition"
  defp skip_reason(:inactive_device), do: "Device is marked inactive"
  defp skip_reason(:unusable_ip), do: "No usable primary IP"
  defp skip_reason(:ambiguous_ip), do: "Conflicting address ownership"
end
