defmodule ServiceRadarWebNGWeb.Settings.IntegrationsLive.HorizonTab do
  @moduledoc """
  LiveComponent for `Settings -> Integrations -> Horizon`.

  Manages operator Horizon API connection settings, encrypted/secret-backed API
  keys, async connection testing, `cloud.serviceradar.horizon-feed` collector
  assignment synchronization, and Horizon dashboard readiness.
  """

  use ServiceRadarWebNGWeb, :live_component

  alias ServiceRadar.Integrations.HorizonSettings
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.HorizonProxy
  alias ServiceRadarWebNG.HorizonProxy.Upstream
  alias ServiceRadarWebNG.Plugins.Assignments
  alias ServiceRadarWebNG.Plugins.Packages
  alias ServiceRadarWebNG.RBAC

  @horizon_plugin_id "cloud.serviceradar.horizon-feed"
  @network_credential_ref_prefix "credentialref:network-credential-secret:"

  @feed_mode_options [
    {"Proxy Only (Dashboard & API, no collector)", "proxy_only"},
    {"Accountability-Only (Recommended — bounded views & watchlist, no raw BGP anomaly firehose)", "accountability_only"},
    {"Full Feed (Includes BGP anomalies & full topology)", "full_feed"}
  ]

  @impl true
  def update(assigns, socket) do
    scope = assigns.scope
    available_credentials = Map.get(assigns, :available_credentials, [])
    timezone = user_timezone(scope)

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:scope, scope)
      |> assign(:available_credentials, available_credentials)
      |> assign(:timezone, timezone)

    if Map.get(socket.assigns, :loaded, false) do
      {:ok, socket}
    else
      {:ok, load_all_state(socket)}
    end
  end

  @impl true
  def handle_event("save_horizon_settings", %{"horizon" => params}, socket) do
    scope = socket.assigns.scope

    if RBAC.can?(scope, "settings.integrations.manage") do
      actor = get_actor(scope)
      attrs = build_update_attrs(params)

      case save_settings(actor, socket.assigns.horizon_settings, attrs) do
        {:ok, %HorizonSettings{} = updated} ->
          Upstream.invalidate_cache()
          reloaded = load_horizon_settings(actor) || updated

          send(self(), {:horizon_flash, :info, "Horizon settings saved"})

          {:noreply,
           socket
           |> assign(:horizon_settings, socket_settings(reloaded))
           |> assign(:horizon_form, settings_to_form(reloaded))
           |> assign(:save_error, nil)
           |> assign(:upstream_status, resolve_upstream_status())}

        {:error, reason} ->
          msg = "Failed to save Horizon settings: #{format_error(reason)}"
          send(self(), {:horizon_flash, :error, msg})
          {:noreply, assign(socket, :save_error, msg)}
      end
    else
      send(self(), {:horizon_flash, :error, "Not authorized to manage integrations"})
      {:noreply, socket}
    end
  end

  def handle_event("test_horizon_connection", _params, %{assigns: %{testing_connection: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("test_horizon_connection", _params, socket) do
    scope = socket.assigns.scope

    if RBAC.can?(scope, "settings.integrations.manage") do
      actor = get_actor(scope)

      {:noreply,
       socket
       |> assign(:testing_connection, true)
       |> assign(:test_result, nil)
       |> start_async(:test_horizon_connection, fn -> run_connection_test(actor) end)}
    else
      send(self(), {:horizon_flash, :error, "Not authorized to manage integrations"})
      {:noreply, socket}
    end
  end

  def handle_event("select_collector_agent", %{"collector" => %{"agent_uid" => agent_uid}}, socket) do
    {:noreply, assign(socket, :selected_agent_uid, String.trim(to_string(agent_uid || "")))}
  end

  def handle_event("sync_collector_assignment", params, socket) do
    scope = socket.assigns.scope

    if RBAC.can?(scope, "plugins.assign") do
      agent_uid =
        params
        |> get_in(["collector", "agent_uid"])
        |> case do
          nil -> socket.assigns.selected_agent_uid
          val -> String.trim(to_string(val))
        end

      actor = get_actor(scope)
      settings = load_horizon_settings(actor)

      case sync_collector(
             scope,
             settings,
             socket.assigns.approved_package,
             socket.assigns.collector_assignments,
             agent_uid
           ) do
        {:ok, message} ->
          Upstream.invalidate_cache()
          send(self(), {:horizon_flash, :info, message})

          {:noreply,
           socket
           |> assign(:selected_agent_uid, agent_uid)
           |> assign(:collector_message, {:ok, message})
           |> reload_collector_and_readiness()}

        {:error, message} ->
          send(self(), {:horizon_flash, :error, message})
          {:noreply, assign(socket, :collector_message, {:error, message})}
      end
    else
      send(self(), {:horizon_flash, :error, "Permission plugins.assign is required to sync collector assignments"})
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:test_horizon_connection, {:ok, result}, socket) do
    actor = get_actor(socket.assigns.scope)
    {status, message, banner} = classify_test_result(result)
    tested_at = DateTime.utc_now()

    updated = persist_test_result(actor, socket.assigns.horizon_settings, tested_at, status, message)

    {:noreply,
     socket
     |> assign(:testing_connection, false)
     |> assign(:test_result, banner)
     |> assign(:horizon_settings, socket_settings(updated || socket.assigns.horizon_settings))
     |> assign(:upstream_status, resolve_upstream_status())}
  end

  def handle_async(:test_horizon_connection, {:exit, _reason}, socket) do
    actor = get_actor(socket.assigns.scope)
    message = "Connection test failed unexpectedly"
    tested_at = DateTime.utc_now()

    updated = persist_test_result(actor, socket.assigns.horizon_settings, tested_at, "error", message)

    {:noreply,
     socket
     |> assign(:testing_connection, false)
     |> assign(:test_result, {:error, message})
     |> assign(:horizon_settings, socket_settings(updated || socket.assigns.horizon_settings))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="horizon-integration-panel" class="space-y-4">
      <%!-- Section 1: Horizon API Connection & Credentials --%>
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Horizon API Connection &amp; Credentials</div>
            <p class="text-xs text-sr-muted">
              Configure the Horizon upstream endpoint, feed consumption preset, and API keys for the
              control-plane proxy and collector.
            </p>
          </div>
          <div class="flex items-center gap-2">
            <%= if @horizon_settings && @horizon_settings.enabled do %>
              <.ui_badge size="sm" variant="success">Enabled</.ui_badge>
            <% else %>
              <.ui_badge size="sm" variant="ghost">Disabled</.ui_badge>
            <% end %>
          </div>
        </:header>

        <div
          :if={@save_error}
          id="horizon-save-error"
          class="mb-4 rounded-lg border border-error/30 bg-error/5 px-3 py-2 text-xs text-error"
        >
          {@save_error}
        </div>

        <div
          :if={@test_result}
          id="horizon-test-result-banner"
          class={[
            "mb-4 flex items-center justify-between gap-2 rounded-lg border px-3 py-2 text-xs",
            match?({:ok, _}, @test_result) && "border-success/30 bg-success/5 text-success",
            match?({:error, _}, @test_result) && "border-error/30 bg-error/5 text-error"
          ]}
        >
          <span class="font-medium">{elem(@test_result, 1)}</span>
        </div>

        <form
          id="horizon-settings-form"
          phx-submit="save_horizon_settings"
          phx-target={@myself}
          class="space-y-4"
        >
          <label class="flex items-center gap-2 text-sm text-sr-ink">
            <input type="hidden" name="horizon[enabled]" value="false" />
            <input
              type="checkbox"
              class={ui_checkbox_class()}
              name="horizon[enabled]"
              value="true"
              checked={truthy_param?(Map.get(@horizon_form, "enabled"))}
            />
            <span>Enable Horizon Integration</span>
          </label>

          <div class="grid grid-cols-1 gap-4 lg:grid-cols-2">
            <div>
              <label
                for="horizon-api-base-url"
                class="mb-1 block text-xs uppercase tracking-wider text-sr-muted"
              >
                Horizon API Base URL
              </label>
              <input
                id="horizon-api-base-url"
                type="url"
                name="horizon[api_base_url]"
                value={Map.get(@horizon_form, "api_base_url", HorizonSettings.default_api_base_url())}
                class={ui_field_class(mono: true, class: "w-full")}
                placeholder="https://api.horizon.serviceradar.cloud"
                required
              />
              <p class="mt-1 text-xs text-sr-muted">
                Must use <code>https://</code>
                with a public hostname (no localhost or private IP literals).
              </p>
            </div>

            <div>
              <label
                for="horizon-feed-mode"
                class="mb-1 block text-xs uppercase tracking-wider text-sr-muted"
              >
                Feed / Consumption Mode
              </label>
              <select
                id="horizon-feed-mode"
                name="horizon[feed_mode]"
                class={ui_field_class(class: "w-full")}
              >
                <%= for {label, value} <- feed_mode_options() do %>
                  <option
                    value={value}
                    selected={Map.get(@horizon_form, "feed_mode") == value}
                  >
                    {label}
                  </option>
                <% end %>
              </select>
            </div>
          </div>

          <div class="grid grid-cols-1 gap-4 lg:grid-cols-2">
            <div class="space-y-2 rounded-lg border border-sr-line p-3">
              <div class="flex items-center justify-between gap-2">
                <label for="horizon-api-key" class="text-xs uppercase tracking-wider text-sr-muted">
                  API Key (<code>feed:read</code>)
                </label>
                <%= if @horizon_settings && Map.get(@horizon_settings, :api_key_present) do %>
                  <.ui_badge size="xs" variant="success">Saved</.ui_badge>
                <% else %>
                  <.ui_badge size="xs" variant="ghost">Not set</.ui_badge>
                <% end %>
              </div>
              <input
                id="horizon-api-key"
                type="password"
                name="horizon[api_key]"
                class={ui_field_class(mono: true, class: "w-full")}
                placeholder="hrz_... (leave blank to keep existing)"
                autocomplete="off"
              />
              <label class="flex items-center gap-2 text-xs text-sr-muted">
                <input type="hidden" name="horizon[clear_api_key]" value="false" />
                <input
                  type="checkbox"
                  class={ui_checkbox_class(size: "xs")}
                  name="horizon[clear_api_key]"
                  value="true"
                />
                <span>Clear saved key</span>
              </label>
              <div>
                <label for="horizon-api-key-secret-id" class="mb-1 block text-xs text-sr-muted">
                  Or use reusable credential secret
                </label>
                <select
                  id="horizon-api-key-secret-id"
                  name="horizon[api_key_secret_id]"
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option value="">Use inline encrypted key</option>
                  <%= for secret <- @available_credentials do %>
                    <option
                      value={secret.id}
                      selected={Map.get(@horizon_form, "api_key_secret_id") == secret.id}
                    >
                      {credential_label(secret)}
                    </option>
                  <% end %>
                </select>
              </div>
            </div>

            <div class="space-y-2 rounded-lg border border-sr-line p-3">
              <div class="flex items-center justify-between gap-2">
                <label
                  for="horizon-watchlist-api-key"
                  class="text-xs uppercase tracking-wider text-sr-muted"
                >
                  Watchlist / Write API Key (Optional)
                </label>
                <%= if @horizon_settings && Map.get(@horizon_settings, :watchlist_api_key_present) do %>
                  <.ui_badge size="xs" variant="success">Saved</.ui_badge>
                <% else %>
                  <.ui_badge size="xs" variant="ghost">Not set</.ui_badge>
                <% end %>
              </div>
              <input
                id="horizon-watchlist-api-key"
                type="password"
                name="horizon[watchlist_api_key]"
                class={ui_field_class(mono: true, class: "w-full")}
                placeholder="hrz_... (watchlist:read / watchlist:write)"
                autocomplete="off"
              />
              <label class="flex items-center gap-2 text-xs text-sr-muted">
                <input type="hidden" name="horizon[clear_watchlist_api_key]" value="false" />
                <input
                  type="checkbox"
                  class={ui_checkbox_class(size: "xs")}
                  name="horizon[clear_watchlist_api_key]"
                  value="true"
                />
                <span>Clear saved key</span>
              </label>
              <div>
                <label
                  for="horizon-watchlist-api-key-secret-id"
                  class="mb-1 block text-xs text-sr-muted"
                >
                  Or use reusable credential secret
                </label>
                <select
                  id="horizon-watchlist-api-key-secret-id"
                  name="horizon[watchlist_api_key_secret_id]"
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option value="">Use inline encrypted key</option>
                  <%= for secret <- @available_credentials do %>
                    <option
                      value={secret.id}
                      selected={Map.get(@horizon_form, "watchlist_api_key_secret_id") == secret.id}
                    >
                      {credential_label(secret)}
                    </option>
                  <% end %>
                </select>
              </div>
            </div>
          </div>

          <div class="flex flex-wrap items-center justify-end gap-2">
            <.ui_button
              id="horizon-test-connection-btn"
              type="button"
              size="sm"
              variant="neutral"
              phx-click="test_horizon_connection"
              phx-target={@myself}
              disabled={@testing_connection}
            >
              <.icon name="hero-signal" class="size-4" />
              {if @testing_connection, do: "Testing...", else: "Test Connection"}
            </.ui_button>
            <.ui_button id="horizon-save-btn" type="submit" size="sm" variant="primary">
              <.icon name="hero-check" class="size-4" /> Save Settings
            </.ui_button>
          </div>
        </form>
      </.ui_panel>

      <%!-- Section 2: Collector Assignment Sync --%>
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">
              Collector Assignment Sync (<code>{@horizon_plugin_id}</code>)
            </div>
            <p class="text-xs text-sr-muted">
              Synchronize the WASI Horizon feed collector assignment with your selected consumption preset.
            </p>
          </div>
          <div>
            <%= if @approved_package do %>
              <.ui_badge size="sm" variant="success">
                v{@approved_package.version} approved
              </.ui_badge>
            <% else %>
              <.ui_badge size="sm" variant="warning">Package not approved</.ui_badge>
            <% end %>
          </div>
        </:header>

        <div
          :if={@collector_message}
          id="horizon-collector-message"
          class={[
            "mb-4 rounded-lg border px-3 py-2 text-xs",
            match?({:ok, _}, @collector_message) && "border-success/30 bg-success/5 text-success",
            match?({:error, _}, @collector_message) && "border-error/30 bg-error/5 text-error"
          ]}
        >
          {elem(@collector_message, 1)}
        </div>

        <div class="space-y-4">
          <div class="rounded-lg border border-sr-line p-3 text-xs">
            <div class="font-medium text-sr-ink">
              Target preset: {feed_mode_label(@horizon_settings && @horizon_settings.feed_mode)}
            </div>
            <p class="mt-1 text-sr-muted">
              {feed_mode_collector_summary(@horizon_settings && @horizon_settings.feed_mode)}
            </p>
          </div>

          <div>
            <div class="mb-2 text-xs font-medium uppercase tracking-wider text-sr-muted">
              Current Assignments ({length(@collector_assignments)})
            </div>
            <%= if @collector_assignments == [] do %>
              <p class="text-xs text-sr-muted">
                No <code>{@horizon_plugin_id}</code> assignments configured.
              </p>
            <% else %>
              <div class="overflow-x-auto">
                <table class="sr-ui-table sr-ui-table-sm w-full text-xs">
                  <thead>
                    <tr>
                      <th>Agent</th>
                      <th>Status</th>
                      <th>Preset</th>
                      <th>Interval</th>
                    </tr>
                  </thead>
                  <tbody>
                    <%= for assignment <- @collector_assignments do %>
                      <tr>
                        <td class="font-mono">{assignment.agent_uid}</td>
                        <td>
                          <%= if assignment.enabled do %>
                            <.ui_badge size="xs" variant="success">Enabled</.ui_badge>
                          <% else %>
                            <.ui_badge size="xs" variant="ghost">Disabled</.ui_badge>
                          <% end %>
                        </td>
                        <td>{detect_assignment_preset(assignment)}</td>
                        <td class="font-mono">{assignment.interval_seconds}s</td>
                      </tr>
                    <% end %>
                  </tbody>
                </table>
              </div>
            <% end %>
          </div>

          <%= if @can_assign_plugins do %>
            <form
              id="horizon-collector-sync-form"
              phx-submit="sync_collector_assignment"
              phx-target={@myself}
              class="flex flex-wrap items-end justify-between gap-3 border-t border-sr-line pt-3"
            >
              <div class="min-w-[240px] flex-1">
                <label for="horizon-collector-agent" class="mb-1 block text-xs text-sr-muted">
                  Target Agent
                </label>
                <select
                  id="horizon-collector-agent"
                  name="collector[agent_uid]"
                  phx-change="select_collector_agent"
                  phx-target={@myself}
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option value="">Select an agent...</option>
                  <%= for {label, uid} <- @collector_agent_options do %>
                    <option value={uid} selected={@selected_agent_uid == uid}>
                      {label}
                    </option>
                  <% end %>
                </select>
              </div>
              <.ui_button
                id="horizon-sync-collector-btn"
                type="submit"
                size="sm"
                variant="primary"
              >
                <.icon name="hero-arrow-path" class="size-4" /> Sync Collector Assignment
              </.ui_button>
            </form>
          <% else %>
            <p class="border-t border-sr-line pt-3 text-xs text-sr-muted">
              Read-only view: <code>plugins.assign</code>
              permission is required to sync collector assignments.
            </p>
          <% end %>
        </div>
      </.ui_panel>

      <%!-- Section 3: Readiness & Dashboard Status --%>
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Readiness &amp; Dashboard Status</div>
            <p class="text-xs text-sr-muted">
              Active proxy upstream source, latest connectivity test result, and dashboard availability.
            </p>
          </div>
          <.link
            :if={@horizon_dashboard_instance}
            id="open-horizon-dashboard-link"
            navigate={~p"/dashboards/horizon"}
            class="sr-ui-btn sr-ui-btn-sm sr-ui-btn-primary"
          >
            <.icon name="hero-arrow-top-right-on-square" class="size-4" /> Open Horizon Dashboard
          </.link>
        </:header>

        <div class="grid grid-cols-1 gap-4 md:grid-cols-3">
          <div class="rounded-lg border border-sr-line p-3">
            <div class="text-xs uppercase tracking-wider text-sr-muted">Active Upstream Source</div>
            <div class="mt-2 flex items-center gap-2">
              <.ui_badge size="sm" variant={upstream_source_variant(@upstream_status)}>
                {upstream_source_label(@upstream_status)}
              </.ui_badge>
            </div>
            <div
              :if={@upstream_status[:base_url]}
              class="mt-1 truncate font-mono text-xs text-sr-muted"
            >
              {@upstream_status[:base_url]}
            </div>
          </div>

          <div class="rounded-lg border border-sr-line p-3">
            <div class="text-xs uppercase tracking-wider text-sr-muted">Last Connection Test</div>
            <div class="mt-2 flex items-center gap-2">
              <%= case @horizon_settings && @horizon_settings.last_test_status do %>
                <% "ok" -> %>
                  <.ui_badge size="sm" variant="success">Passed</.ui_badge>
                <% "error" -> %>
                  <.ui_badge size="sm" variant="error">Failed</.ui_badge>
                <% _ -> %>
                  <.ui_badge size="sm" variant="ghost">Untested</.ui_badge>
              <% end %>
              <span class="text-xs text-sr-muted">
                <.user_time
                  id="horizon-settings-last-tested-at"
                  value={@horizon_settings && @horizon_settings.last_tested_at}
                  timezone={@timezone}
                  style={:compact}
                  fallback="Never"
                />
              </span>
            </div>
            <p
              :if={@horizon_settings && @horizon_settings.last_test_message}
              class="mt-1 text-xs text-sr-muted"
            >
              {@horizon_settings.last_test_message}
            </p>
          </div>

          <div class="rounded-lg border border-sr-line p-3">
            <div class="text-xs uppercase tracking-wider text-sr-muted">
              Dashboard (<code>/dashboards/horizon</code>)
            </div>
            <div class="mt-2 flex items-center gap-2">
              <%= if @horizon_dashboard_instance do %>
                <.ui_badge size="sm" variant="success">Ready</.ui_badge>
              <% else %>
                <.ui_badge size="sm" variant="ghost">Not Enabled</.ui_badge>
              <% end %>
            </div>
            <p class="mt-1 text-xs text-sr-muted">
              <%= if @horizon_dashboard_instance do %>
                Enabled as {@horizon_dashboard_instance.name || "Horizon"}.
              <% else %>
                Install and enable the Horizon dashboard package to open <code>/dashboards/horizon</code>.
              <% end %>
            </p>
          </div>
        </div>
      </.ui_panel>
    </div>
    """
  end

  defp load_all_state(socket) do
    scope = socket.assigns.scope
    actor = get_actor(scope)
    settings = load_horizon_settings(actor)

    socket
    |> assign(:loaded, true)
    |> assign(:horizon_plugin_id, @horizon_plugin_id)
    |> assign(:horizon_settings, socket_settings(settings))
    |> assign(:horizon_form, settings_to_form(settings))
    |> assign(:save_error, nil)
    |> assign(:testing_connection, false)
    |> assign(:test_result, nil)
    |> assign(:collector_message, nil)
    |> assign(:can_assign_plugins, RBAC.can?(scope, "plugins.assign"))
    |> reload_collector_and_readiness()
  end

  defp reload_collector_and_readiness(socket) do
    scope = socket.assigns.scope
    approved_package = latest_approved_horizon_package(scope)
    assignments = list_horizon_assignments(scope)
    assignable_agents = Assignments.assignable_agents(scope)
    agent_options = build_collector_agent_options(assignable_agents, assignments)

    selected_agent_uid =
      case Map.get(socket.assigns, :selected_agent_uid) do
        uid when is_binary(uid) and uid != "" -> uid
        _ -> default_selected_agent_uid(assignments, agent_options)
      end

    socket
    |> assign(:approved_package, approved_package)
    |> assign(:collector_assignments, assignments)
    |> assign(:collector_agent_options, agent_options)
    |> assign(:selected_agent_uid, selected_agent_uid)
    |> assign(:upstream_status, resolve_upstream_status())
    |> assign(:horizon_dashboard_instance, load_horizon_dashboard_instance(scope))
  end

  defp load_horizon_settings(actor) do
    case HorizonSettings.get_settings(actor: actor) do
      {:ok, %HorizonSettings{} = settings} ->
        settings

      _ ->
        case HorizonSettings.create(%{}, actor: actor) do
          {:ok, %HorizonSettings{} = settings} -> settings
          _ -> nil
        end
    end
  end

  defp save_settings(actor, %HorizonSettings{} = settings, attrs) do
    HorizonSettings.update_settings(settings, attrs, actor: actor)
  end

  defp save_settings(actor, _settings, attrs) do
    case HorizonSettings.create(attrs, actor: actor) do
      {:ok, settings} ->
        {:ok, settings}

      {:error, create_error} ->
        case HorizonSettings.get_settings(actor: actor) do
          {:ok, %HorizonSettings{} = existing} ->
            HorizonSettings.update_settings(existing, attrs, actor: actor)

          _ ->
            {:error, create_error}
        end
    end
  end

  defp persist_test_result(actor, settings, tested_at, status, message) do
    record =
      case settings do
        %HorizonSettings{} = existing -> existing
        _ -> load_horizon_settings(actor)
      end

    case record do
      %HorizonSettings{} = rec ->
        case HorizonSettings.record_test_result(
               rec,
               %{
                 last_tested_at: tested_at,
                 last_test_status: status,
                 last_test_message: message
               },
               actor: actor
             ) do
          {:ok, _updated} -> load_horizon_settings(actor)
          _ -> rec
        end

      _ ->
        nil
    end
  end

  defp run_connection_test(actor) do
    case HorizonSettings.get_settings(actor: actor) do
      {:ok, %HorizonSettings{} = settings} ->
        case Upstream.resolve_settings_credentials(settings) do
          {:ok, target} -> HorizonProxy.test_connection(target)
          {:error, :not_configured} -> HorizonProxy.test_connection(:current)
        end

      _ ->
        HorizonProxy.test_connection(:current)
    end
  end

  defp classify_test_result({:ok, %{latency_ms: latency_ms, body_summary: summary}}) do
    msg = "Connected (#{summary}) in #{latency_ms} ms"
    {"ok", msg, {:ok, msg}}
  end

  defp classify_test_result({:error, :not_configured}) do
    msg = "Horizon is not configured. Enter an API base URL and API key, then save settings first."
    {"error", msg, {:error, msg}}
  end

  defp classify_test_result({:error, :invalid_upstream_url}) do
    msg = "Invalid Horizon API base URL (must be a public https:// endpoint)."
    {"error", msg, {:error, msg}}
  end

  defp classify_test_result({:error, :unauthorized}) do
    msg = "Authentication failed (HTTP 401/403). Check your Horizon API key."
    {"error", msg, {:error, msg}}
  end

  defp classify_test_result({:error, :upstream_timeout}) do
    msg = "Connection timed out while contacting Horizon."
    {"error", msg, {:error, msg}}
  end

  defp classify_test_result({:error, :upstream_unavailable}) do
    msg = "Unable to reach Horizon upstream."
    {"error", msg, {:error, msg}}
  end

  defp classify_test_result({:error, {:http_error, status}}) do
    msg = "Horizon returned unexpected HTTP #{status}."
    {"error", msg, {:error, msg}}
  end

  defp classify_test_result(_other) do
    msg = "Connection test failed."
    {"error", msg, {:error, msg}}
  end

  defp sync_collector(scope, %HorizonSettings{feed_mode: "proxy_only"}, _package, assignments, _agent_uid) do
    enabled = Enum.filter(assignments, & &1.enabled)

    enabled
    |> Enum.reduce_while(:ok, fn assignment, :ok ->
      case Assignments.update(assignment.id, %{enabled: false}, scope: scope) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, "Failed to disable collector assignment: #{format_error(reason)}"}}
      end
    end)
    |> case do
      :ok ->
        if enabled == [] do
          {:ok, "Proxy-only mode active: no collector assignments enabled."}
        else
          {:ok, "Disabled #{length(enabled)} Horizon collector assignment(s) for proxy-only mode."}
        end

      {:error, _} = err ->
        err
    end
  end

  defp sync_collector(_scope, nil, _package, _assignments, _agent_uid) do
    {:error, "Save Horizon settings before syncing the collector assignment."}
  end

  defp sync_collector(_scope, _settings, nil, _assignments, _agent_uid) do
    {:error, "No approved #{@horizon_plugin_id} plugin package found."}
  end

  defp sync_collector(_scope, _settings, _package, _assignments, agent_uid)
       when not is_binary(agent_uid) or agent_uid == "" do
    {:error, "Select a target agent to sync the Horizon collector assignment."}
  end

  defp sync_collector(scope, %HorizonSettings{} = settings, %PluginPackage{} = package, assignments, agent_uid) do
    preset_params = collector_params_for_settings(settings)

    case Enum.find(assignments, &(&1.agent_uid == agent_uid)) do
      %PluginAssignment{} = existing ->
        merged_params = Map.merge(existing.params || %{}, preset_params)

        case Assignments.update(
               existing.id,
               %{
                 plugin_package_id: package.id,
                 enabled: true,
                 interval_seconds: 60,
                 params: merged_params
               },
               scope: scope
             ) do
          {:ok, _updated} ->
            {:ok, "Synced #{feed_mode_label(settings.feed_mode)} collector assignment on #{agent_uid}."}

          {:error, reason} ->
            {:error, "Failed to update collector assignment: #{format_error(reason)}"}
        end

      nil ->
        case Assignments.create(
               %{
                 agent_uid: agent_uid,
                 plugin_package_id: package.id,
                 enabled: true,
                 interval_seconds: 60,
                 params: preset_params
               },
               scope: scope
             ) do
          {:ok, _created} ->
            {:ok, "Created #{feed_mode_label(settings.feed_mode)} collector assignment on #{agent_uid}."}

          {:error, reason} ->
            {:error, "Failed to create collector assignment: #{format_error(reason)}"}
        end
    end
  end

  @doc false
  def collector_params_for_mode("accountability_only") do
    %{
      "page_limit" => 500,
      "max_bgp_pages" => 1,
      "topology_compact" => true,
      "poll_bgp_anomalies" => false,
      "poll_bgp_watchlist" => true,
      "poll_bgp_zombies" => true,
      "poll_adaptive_alerts" => true,
      "poll_bgp_report" => true
    }
  end

  def collector_params_for_mode("full_feed") do
    %{
      "page_limit" => 500,
      "max_bgp_pages" => 3,
      "topology_compact" => false,
      "poll_bgp_anomalies" => true,
      "poll_bgp_watchlist" => true,
      "poll_bgp_zombies" => true,
      "poll_adaptive_alerts" => true,
      "poll_bgp_report" => true
    }
  end

  def collector_params_for_mode(_), do: %{}

  defp collector_params_for_settings(%HorizonSettings{} = settings) do
    settings.feed_mode
    |> collector_params_for_mode()
    |> maybe_put_non_empty("api_base_url", settings.api_base_url)
    |> maybe_put_secret_param("api_key_secret_ref", settings.api_key_secret_id, settings.api_key)
    |> maybe_put_secret_param(
      "watchlist_api_key_secret_ref",
      settings.watchlist_api_key_secret_id,
      settings.watchlist_api_key
    )
  end

  defp maybe_put_non_empty(map, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> map
      trimmed -> Map.put(map, key, trimmed)
    end
  end

  defp maybe_put_non_empty(map, _key, _value), do: map

  defp maybe_put_secret_param(map, key, secret_id, _inline) when is_binary(secret_id) and secret_id != "" do
    Map.put(map, key, @network_credential_ref_prefix <> secret_id)
  end

  defp maybe_put_secret_param(map, key, _secret_id, inline) when is_binary(inline) do
    case String.trim(inline) do
      "" -> map
      trimmed -> Map.put(map, key, trimmed)
    end
  end

  defp maybe_put_secret_param(map, _key, _secret_id, _inline), do: map

  defp latest_approved_horizon_package(scope) do
    %{plugin_id: @horizon_plugin_id, status: :approved, limit: 1}
    |> Packages.list(scope: scope)
    |> List.first()
  rescue
    _ -> nil
  end

  defp list_horizon_assignments(scope) do
    Assignments.list(%{plugin_id: @horizon_plugin_id, limit: 25}, scope: scope)
  rescue
    _ -> []
  end

  defp build_collector_agent_options(assignable_agents, assignments) do
    agent_map =
      Map.new(assignable_agents, fn agent ->
        label =
          if is_binary(agent.name) and agent.name != "" and agent.name != agent.uid do
            "#{agent.name} (#{agent.uid})"
          else
            agent.uid
          end

        {agent.uid, label}
      end)

    merged =
      Enum.reduce(assignments, agent_map, fn assignment, acc ->
        Map.put_new(acc, assignment.agent_uid, assignment.agent_uid)
      end)

    merged
    |> Enum.map(fn {uid, label} -> {label, uid} end)
    |> Enum.sort_by(fn {label, _uid} -> String.downcase(label) end)
  end

  defp default_selected_agent_uid([%PluginAssignment{agent_uid: uid} | _], _options), do: uid
  defp default_selected_agent_uid([], [{_label, uid} | _]), do: uid
  defp default_selected_agent_uid(_, _), do: ""

  defp detect_assignment_preset(%PluginAssignment{params: params}) when is_map(params) do
    cond do
      params["poll_bgp_anomalies"] == false and params["topology_compact"] == true ->
        "Accountability-Only"

      params["poll_bgp_anomalies"] == true and params["topology_compact"] == false ->
        "Full Feed"

      true ->
        "Custom"
    end
  end

  defp detect_assignment_preset(_), do: "Custom"

  defp resolve_upstream_status do
    case Upstream.resolve_with_source() do
      {:ok, %{source: source, base_url: base_url}} ->
        %{status: :ok, source: source, base_url: base_url}

      {:error, reason} ->
        %{status: :error, reason: reason, source: nil, base_url: nil}
    end
  end

  defp load_horizon_dashboard_instance(scope) do
    case Dashboards.get_enabled_instance_by_slug("horizon", scope: scope) do
      {:ok, instance} -> instance
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # Strip decrypted plaintext secrets before storing settings in LiveComponent assigns.
  defp socket_settings(%HorizonSettings{} = settings) do
    settings
    |> Map.put(:api_key, nil)
    |> Map.put(:watchlist_api_key, nil)
  end

  defp socket_settings(other), do: other

  defp settings_to_form(nil) do
    %{
      "enabled" => false,
      "api_base_url" => HorizonSettings.default_api_base_url(),
      "feed_mode" => "accountability_only",
      "api_key_secret_id" => "",
      "watchlist_api_key_secret_id" => ""
    }
  end

  defp settings_to_form(%HorizonSettings{} = settings) do
    %{
      "enabled" => truthy_param?(settings.enabled),
      "api_base_url" => settings.api_base_url || HorizonSettings.default_api_base_url(),
      "feed_mode" => settings.feed_mode || "accountability_only",
      "api_key_secret_id" => settings.api_key_secret_id || "",
      "watchlist_api_key_secret_id" => settings.watchlist_api_key_secret_id || ""
    }
  end

  defp build_update_attrs(params) when is_map(params) do
    %{
      enabled: truthy_param?(Map.get(params, "enabled")),
      api_base_url: params |> Map.get("api_base_url", "") |> to_string() |> String.trim(),
      feed_mode: params |> Map.get("feed_mode", "accountability_only") |> to_string() |> String.trim(),
      api_key_secret_id: blank_to_nil(Map.get(params, "api_key_secret_id")),
      watchlist_api_key_secret_id: blank_to_nil(Map.get(params, "watchlist_api_key_secret_id")),
      clear_api_key: truthy_param?(Map.get(params, "clear_api_key")),
      clear_watchlist_api_key: truthy_param?(Map.get(params, "clear_watchlist_api_key"))
    }
    |> maybe_put_secret_arg(:api_key, Map.get(params, "api_key"))
    |> maybe_put_secret_arg(:watchlist_api_key, Map.get(params, "watchlist_api_key"))
  end

  defp maybe_put_secret_arg(attrs, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> attrs
      trimmed -> Map.put(attrs, key, trimmed)
    end
  end

  defp maybe_put_secret_arg(attrs, _key, _value), do: attrs

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp feed_mode_options, do: @feed_mode_options

  defp feed_mode_label("proxy_only"), do: "Proxy Only"
  defp feed_mode_label("full_feed"), do: "Full Feed"
  defp feed_mode_label(_), do: "Accountability-Only"

  defp feed_mode_collector_summary("proxy_only") do
    "Disables any active cloud.serviceradar.horizon-feed assignment; Horizon is accessed solely through the control-plane proxy."
  end

  defp feed_mode_collector_summary("full_feed") do
    "60s interval, page_limit=500, max_bgp_pages=3, topology_compact=false, poll_bgp_anomalies=true, watchlist/zombies/adaptive alerts/report enabled."
  end

  defp feed_mode_collector_summary(_) do
    "60s interval, page_limit=500, max_bgp_pages=1, topology_compact=true, poll_bgp_anomalies=false, watchlist/zombies/adaptive alerts/report enabled."
  end

  defp upstream_source_label(%{status: :ok, source: :horizon_settings}), do: "Horizon Settings"
  defp upstream_source_label(%{status: :ok, source: :plugin_assignment}), do: "Plugin Assignment (Legacy)"
  defp upstream_source_label(%{status: :ok, source: :env}), do: "Environment"
  defp upstream_source_label(%{status: :ok, source: :custom}), do: "Custom"
  defp upstream_source_label(_), do: "Not Configured"

  defp upstream_source_variant(%{status: :ok, source: :horizon_settings}), do: "success"
  defp upstream_source_variant(%{status: :ok, source: :plugin_assignment}), do: "warning"
  defp upstream_source_variant(%{status: :ok, source: :env}), do: "info"
  defp upstream_source_variant(%{status: :ok, source: :custom}), do: "info"
  defp upstream_source_variant(_), do: "ghost"

  defp credential_label(secret) do
    provider = if is_binary(secret.provider) and secret.provider != "", do: " (#{secret.provider})", else: ""
    "#{secret.name}#{provider}"
  end

  defp get_actor(%{user: user}), do: user
  defp get_actor(_), do: nil

  defp user_timezone(%{user: %{timezone: tz}}) when is_binary(tz) and tz != "", do: tz
  defp user_timezone(_), do: "Etc/UTC"

  defp truthy_param?(true), do: true
  defp truthy_param?("true"), do: true
  defp truthy_param?("1"), do: true
  defp truthy_param?("on"), do: true
  defp truthy_param?(_), do: false

  defp format_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} when not is_nil(field) -> "#{field} #{message}"
      %{message: message} -> message
      _ -> "Validation error"
    end)
  end

  defp format_error(%Ash.Error.Forbidden{}), do: "Not authorized"
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason) when is_atom(reason), do: to_string(reason)
  defp format_error(_), do: "Unexpected error"
end
