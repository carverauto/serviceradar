defmodule ServiceRadarWebNGWeb.Settings.NetflowLive.Index do
  @moduledoc """
  Admin-managed NetFlow settings.

  Currently includes:
  - Local CIDRs used for directionality tagging (inbound/outbound/internal/external)
  """

  use ServiceRadarWebNGWeb, :live_view

  alias Ash.Page.Keyset
  alias AshPhoenix.Form
  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadar.Observability.GeoLiteMmdbDownloadWorker
  alias ServiceRadar.Observability.IpEnrichmentRefreshWorker
  alias ServiceRadar.Observability.NetflowAppClassificationRule
  alias ServiceRadar.Observability.NetflowLocalCidr
  alias ServiceRadar.Observability.NetflowSettings
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.RuntimeFeatureTogglesComponents
  alias ServiceRadarWebNGWeb.Settings.Shell

  require Ash.Query

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.netflow.manage") do
      RuntimeFeatureTogglesComponents.subscribe_if_connected(socket)

      loaded =
        if connected?(socket) do
          [
            settings: fn -> load_settings(scope) end,
            cidrs: fn -> load_cidrs(scope) end,
            app_rules: fn -> load_app_rules(scope) end,
            mapbox: fn -> load_mapbox(scope) end
          ]
          |> Task.async_stream(
            fn {key, fun} -> {key, fun.()} end,
            max_concurrency: 4,
            ordered: true,
            timeout: :infinity
          )
          |> Map.new(fn {:ok, pair} -> pair end)
        else
          %{settings: nil, cidrs: [], app_rules: [], mapbox: nil}
        end

      settings = loaded.settings

      {:ok,
       socket
       |> assign(:page_title, "Network Flow Settings")
       |> assign(:current_path, "/settings/flows")
       |> assign(:runtime_toggles, RuntimeFeatureTogglesComponents.load_toggles(:geoip))
       |> assign(:cidrs, loaded.cidrs)
       |> assign(:app_rules, loaded.app_rules)
       |> assign(:settings, settings)
       |> assign(:settings_form, settings_to_form(settings))
       |> assign(:can_manage_anomaly?, RBAC.can?(scope, "observability.alerts.manage"))
       |> assign(:selected, nil)
       |> assign(:ash_form, nil)
       |> assign(:form, nil)
       |> assign(:form_kind, nil)
       |> assign(:mapbox, loaded.mapbox)}
    else
      {:ok,
       socket
       |> put_flash(:error, "Not authorized to manage NetFlow settings")
       |> redirect(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Network Flow Settings")
    |> assign(:current_path, "/settings/flows")
    |> assign(:selected, nil)
    |> assign(:ash_form, nil)
    |> assign(:form, nil)
    |> assign(:form_kind, nil)
  end

  defp apply_action(socket, :new, _params) do
    scope = socket.assigns.current_scope

    ash_form =
      Form.for_create(NetflowLocalCidr, :create, domain: ServiceRadar.Observability, scope: scope)

    socket
    |> assign(:page_title, "Add Local CIDR")
    |> assign(:current_path, "/settings/flows")
    |> assign(:selected, nil)
    |> assign(:ash_form, ash_form)
    |> assign(:form, to_form(ash_form))
    |> assign(:form_kind, :cidr)
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    scope = socket.assigns.current_scope

    case get_cidr(scope, id) do
      nil ->
        socket
        |> put_flash(:error, "CIDR not found")
        |> push_navigate(to: ~p"/settings/flows")

      cidr ->
        ash_form =
          Form.for_update(cidr, :update, domain: ServiceRadar.Observability, scope: scope)

        socket
        |> assign(:page_title, "Edit Local CIDR")
        |> assign(:current_path, "/settings/flows")
        |> assign(:selected, cidr)
        |> assign(:ash_form, ash_form)
        |> assign(:form, to_form(ash_form))
        |> assign(:form_kind, :cidr)
    end
  end

  defp apply_action(socket, :new_app_rule, _params) do
    scope = socket.assigns.current_scope

    ash_form =
      Form.for_create(NetflowAppClassificationRule, :create,
        domain: ServiceRadar.Observability,
        scope: scope
      )

    socket
    |> assign(:page_title, "Add App Rule")
    |> assign(:current_path, "/settings/flows")
    |> assign(:selected, nil)
    |> assign(:ash_form, ash_form)
    |> assign(:form, to_form(ash_form))
    |> assign(:form_kind, :app_rule)
  end

  defp apply_action(socket, :edit_app_rule, %{"id" => id}) do
    scope = socket.assigns.current_scope

    case get_app_rule(scope, id) do
      nil ->
        socket
        |> put_flash(:error, "Rule not found")
        |> push_navigate(to: ~p"/settings/flows")

      rule ->
        ash_form =
          Form.for_update(rule, :update, domain: ServiceRadar.Observability, scope: scope)

        socket
        |> assign(:page_title, "Edit App Rule")
        |> assign(:current_path, "/settings/flows")
        |> assign(:selected, rule)
        |> assign(:ash_form, ash_form)
        |> assign(:form, to_form(ash_form))
        |> assign(:form_kind, :app_rule)
    end
  end

  @impl true
  def handle_info({:runtime_feature_settings_updated, _payload}, socket) do
    {:noreply, assign(socket, :runtime_toggles, RuntimeFeatureTogglesComponents.load_toggles(:geoip))}
  end

  @impl true
  def handle_event("set_runtime_toggle", %{"key" => key, "enabled" => enabled}, socket) do
    RuntimeFeatureTogglesComponents.handle_set_event(
      socket,
      :geoip,
      "settings.netflow.manage",
      key,
      enabled
    )
  end

  def handle_event("reset_runtime_toggle", %{"key" => key}, socket) do
    RuntimeFeatureTogglesComponents.handle_reset_event(
      socket,
      :geoip,
      "settings.netflow.manage",
      key
    )
  end

  def handle_event("validate", %{"form" => params}, socket) do
    ash_form = socket.assigns.ash_form
    ash_form = Form.validate(ash_form, params)

    {:noreply,
     socket
     |> assign(:ash_form, ash_form)
     |> assign(:form, to_form(ash_form))}
  end

  def handle_event("map_pick", %{"latitude" => latitude, "longitude" => longitude}, socket) do
    if socket.assigns.form_kind == :cidr and socket.assigns.ash_form do
      params =
        socket.assigns.ash_form
        |> Form.params()
        |> stringify_form_params()
        |> Map.put("latitude", latitude)
        |> Map.put("longitude", longitude)

      ash_form = Form.validate(socket.assigns.ash_form, params)

      {:noreply,
       socket
       |> assign(:ash_form, ash_form)
       |> assign(:form, to_form(ash_form))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("save", %{"form" => params}, socket) do
    ash_form = socket.assigns.ash_form

    case Form.submit(ash_form, params: params) do
      {:ok, _record} ->
        {:noreply,
         socket
         |> put_flash(:info, "Saved")
         |> assign(:cidrs, load_cidrs(socket.assigns.current_scope))
         |> assign(:app_rules, load_app_rules(socket.assigns.current_scope))
         |> push_navigate(to: ~p"/settings/flows")}

      {:error, ash_form} ->
        {:noreply,
         socket
         |> put_flash(:error, "Validation error")
         |> assign(:ash_form, ash_form)
         |> assign(:form, to_form(ash_form))}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case get_cidr(scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "CIDR not found")}

      cidr ->
        case Ash.destroy(cidr, scope: scope) do
          :ok ->
            {:noreply,
             socket
             |> put_flash(:info, "Deleted")
             |> assign(:cidrs, load_cidrs(scope))}

          {:error, err} ->
            {:noreply, put_flash(socket, :error, format_ash_error(err))}
        end
    end
  end

  def handle_event("delete_rule", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case get_app_rule(scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "Rule not found")}

      rule ->
        case Ash.destroy(rule, actor: scope.user) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:info, "Deleted")
             |> assign(:app_rules, load_app_rules(scope))}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to delete rule")}
        end
    end
  end

  def handle_event("settings_validate", %{"settings" => params}, socket) do
    # Keep the in-memory form state in sync; we intentionally avoid clearing secrets
    # unless the user explicitly checks the "clear" box.
    {:noreply, assign(socket, :settings_form, merge_settings_form(socket.assigns.settings_form, params))}
  end

  def handle_event("settings_save", %{"settings" => params}, socket) do
    scope = socket.assigns.current_scope
    user = scope.user

    settings = socket.assigns.settings || load_settings(scope)

    update_params = build_settings_update_params(params)

    result =
      case settings do
        %NetflowSettings{} = record ->
          NetflowSettings.update_settings(record, update_params, actor: user)

        _ ->
          NetflowSettings.create(update_params, actor: user)
      end

    case result do
      {:ok, %NetflowSettings{} = updated} ->
        # Reload to ensure calculated fields like `ipinfo_api_key_present` are available
        # for immediate UI feedback after saving a token.
        updated = load_settings(scope) || updated

        {:noreply,
         socket
         |> put_flash(:info, "Saved settings")
         |> assign(:settings, updated)
         |> assign(:settings_form, settings_to_form(updated))}

      {:error, err} ->
        {:noreply, put_flash(socket, :error, "Failed to save settings: #{inspect(err)}")}
    end
  end

  def handle_event("run_mmdb_refresh", _params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.netflow.manage") do
      case ObanSupport.safe_insert(GeoLiteMmdbDownloadWorker.new(%{force: true})) do
        {:ok, _job} ->
          {:noreply, put_flash(socket, :info, "Queued MMDB refresh job")}

        {:error, :oban_unavailable} ->
          {:noreply, put_flash(socket, :error, "Oban is unavailable in this environment.")}

        {:error, err} ->
          {:noreply, put_flash(socket, :error, "Failed to queue job: #{inspect(err)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_event("run_enrichment_refresh", _params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.netflow.manage") do
      case ObanSupport.safe_insert(IpEnrichmentRefreshWorker.new(%{})) do
        {:ok, _job} ->
          {:noreply, put_flash(socket, :info, "Queued enrichment refresh job")}

        {:error, :oban_unavailable} ->
          {:noreply, put_flash(socket, :error, "Oban is unavailable in this environment.")}

        {:error, err} ->
          {:noreply, put_flash(socket, :error, "Failed to queue job: #{inspect(err)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_event("run_ipinfo_mmdb_refresh", _params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.netflow.manage") do
      case ObanSupport.safe_insert(ServiceRadar.Observability.IpinfoMmdbDownloadWorker.new(%{force: true})) do
        {:ok, _job} ->
          {:noreply, put_flash(socket, :info, "Queued ipinfo MMDB refresh job")}

        {:error, :oban_unavailable} ->
          {:noreply, put_flash(socket, :error, "Oban is unavailable in this environment.")}

        {:error, err} ->
          {:noreply, put_flash(socket, :error, "Failed to queue job: #{inspect(err)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/settings/flows"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="grid gap-6 lg:grid-cols-[1fr,520px]">
          <section class="space-y-4">
            <div>
              <h1 class="text-xl font-semibold">Network Flows</h1>
              <p class="text-sm text-sr-muted">
                Configure directionality tagging based on local networks. These CIDRs are used by SRQL
                queries and enrichment pipelines to label flows as inbound/outbound/internal/external.
              </p>
            </div>

            <RuntimeFeatureTogglesComponents.runtime_feature_toggle_card
              id="geoip-runtime-toggles"
              title="GeoIP Enrichment"
              description="Enables or disables GeoLite2 City lookups live across cluster nodes when GeoLite2-City.mmdb is present on disk."
              toggles={@runtime_toggles}
            />

            <div class="rounded-xl border border-sr-line bg-sr-surface p-4">
              <h2 class="text-sm font-semibold">Optional Enrichment and Security</h2>
              <p class="text-xs text-sr-muted mt-1">
                These settings are deployment-scoped. External providers are only used by background jobs,
                never at query time.
              </p>

              <.form
                :if={@settings_form}
                for={@settings_form}
                id="netflow-settings-form"
                phx-change="settings_validate"
                phx-submit="settings_save"
              >
                <input
                  type="hidden"
                  name="settings[anomaly_enabled]"
                  value={to_string(@settings_form[:anomaly_enabled].value || false)}
                />
                <input
                  type="hidden"
                  name="settings[anomaly_baseline_window_seconds]"
                  value={@settings_form[:anomaly_baseline_window_seconds].value}
                />
                <input
                  type="hidden"
                  name="settings[anomaly_threshold_percent]"
                  value={@settings_form[:anomaly_threshold_percent].value}
                />

                <div class="mt-4 grid grid-cols-1 gap-4">
                  <div class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
                    <div class="flex items-center justify-between gap-3">
                      <div>
                        <div class="text-xs font-semibold">GeoIP (MMDB)</div>
                        <div class="text-xs text-sr-muted mt-1">
                          GeoIP is populated by background jobs and stored in `ip_geo_enrichment_cache`.
                        </div>
                      </div>
                      <div class="flex items-center gap-2">
                        <.ui_button
                          type="button"
                          phx-click="run_mmdb_refresh"
                          size="sm"
                          variant="neutral"
                        >
                          Run MMDB refresh
                        </.ui_button>
                        <.ui_button
                          type="button"
                          phx-click="run_enrichment_refresh"
                          size="sm"
                          variant="neutral"
                        >
                          Run enrichment refresh
                        </.ui_button>
                      </div>
                    </div>

                    <div class="mt-3 grid grid-cols-1 gap-3">
                      <.input
                        field={@settings_form[:geoip_enabled]}
                        type="checkbox"
                        label="Enable GeoIP enrichment (background only)"
                      />

                      <div class="grid gap-2 text-xs text-sr-muted">
                        <div class="grid grid-cols-1 gap-1 sm:grid-cols-3 sm:gap-4">
                          <div class="font-semibold text-sr-ink/90">MMDB refresh</div>
                          <div>
                            Last success:
                            <span class="font-mono">
                              <.user_time
                                id="settings-netflow-geolite-mmdb-last-success-at"
                                value={@settings && @settings.geolite_mmdb_last_success_at}
                                timezone={@current_scope.user.timezone || "Etc/UTC"}
                                style={:compact}
                                fallback="—"
                              />
                            </span>
                          </div>
                          <div class="truncate">
                            Last error:
                            <span class="font-mono">
                              {@settings && (@settings.geolite_mmdb_last_error || "—")}
                            </span>
                          </div>
                        </div>

                        <div class="grid grid-cols-1 gap-1 sm:grid-cols-3 sm:gap-4">
                          <div class="font-semibold text-sr-ink/90">IP enrichment</div>
                          <div>
                            Last success:
                            <span class="font-mono">
                              <.user_time
                                id="settings-netflow-ip-enrichment-last-success-at"
                                value={@settings && @settings.ip_enrichment_last_success_at}
                                timezone={@current_scope.user.timezone || "Etc/UTC"}
                                style={:compact}
                                fallback="—"
                              />
                            </span>
                          </div>
                          <div class="truncate">
                            Last error:
                            <span class="font-mono">
                              {@settings && (@settings.ip_enrichment_last_error || "—")}
                            </span>
                          </div>
                        </div>
                      </div>
                    </div>
                  </div>

                  <div class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
                    <div class="text-xs font-semibold">ipinfo.io/lite</div>
                    <div class="text-xs text-sr-muted mt-1">
                      Lite supplies country and ASN only — no city coordinates. The
                      dashboard map still uses GeoLite City plus Local CIDR anchors
                      for placement, and falls back to the ipinfo country when those
                      are missing.
                    </div>
                    <div class="mt-2 grid grid-cols-1 gap-3">
                      <.input
                        field={@settings_form[:ipinfo_enabled]}
                        type="checkbox"
                        label="Enable ipinfo enrichment (background only)"
                      />
                      <.input
                        field={@settings_form[:ipinfo_base_url]}
                        type="text"
                        label="Base URL"
                        placeholder="https://api.ipinfo.io"
                      />

                      <div class="grid grid-cols-1 gap-2">
                        <label class="flex items-center justify-between gap-2 p-0">
                          <span class="text-sm font-medium text-sr-ink">Token (optional)</span>
                        </label>
                        <input
                          class={ui_field_class(class: "w-full")}
                          type="password"
                          name="settings[ipinfo_api_key]"
                          value=""
                          autocomplete="off"
                          placeholder={
                            if ipinfo_token_present?(@settings), do: "(set)", else: "(not set)"
                          }
                        />
                        <div class="text-xs text-sr-muted">
                          Leave blank to keep existing. Check "clear" to remove.
                        </div>
                      </div>

                      <label class="flex items-center gap-2 text-sm">
                        <input
                          type="checkbox"
                          class={ui_checkbox_class()}
                          name="settings[clear_ipinfo_api_key]"
                          value="true"
                        />
                        <span>Clear token</span>
                      </label>

                      <div class="flex items-center justify-end">
                        <.ui_button
                          type="button"
                          phx-click="run_ipinfo_mmdb_refresh"
                          size="sm"
                          variant="neutral"
                        >
                          Run ipinfo MMDB refresh
                        </.ui_button>
                      </div>
                    </div>
                  </div>

                  <div class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
                    <div class="text-xs font-semibold">Threat Intel (Feature Flag)</div>
                    <div class="mt-2 grid grid-cols-1 gap-3">
                      <.input
                        field={@settings_form[:threat_intel_enabled]}
                        type="checkbox"
                        label="Enable threat intel matching"
                      />
                      <div class="grid grid-cols-1 gap-2">
                        <label class="flex items-center justify-between gap-2 p-0">
                          <span class="text-sm font-medium text-sr-ink">
                            Feed URLs (one per line)
                          </span>
                        </label>
                        <textarea
                          class={ui_field_class(class: "w-full min-h-24 py-2.5")}
                          name="settings[threat_intel_feed_urls_text]"
                          rows="3"
                        ><%= Enum.join(Map.get(@settings_form.source, :threat_intel_feed_urls, []) || [], "\n") %></textarea>
                      </div>
                    </div>
                  </div>

                  <div
                    :if={@can_manage_anomaly?}
                    class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3"
                  >
                    <div class="flex items-center justify-between gap-3">
                      <div class="text-xs font-semibold">Anomaly Detection</div>
                      <.ui_button
                        navigate={~p"/settings/anomaly-detection"}
                        size="sm"
                        variant="neutral"
                      >
                        Open anomaly settings
                      </.ui_button>
                    </div>
                  </div>

                  <div class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
                    <div class="text-xs font-semibold">Port Scan Detection (Feature Flag)</div>
                    <div class="mt-2 grid grid-cols-1 gap-3">
                      <.input
                        field={@settings_form[:port_scan_enabled]}
                        type="checkbox"
                        label="Enable port scan flags"
                      />
                      <.input
                        field={@settings_form[:port_scan_window_seconds]}
                        type="number"
                        label="Window seconds"
                      />
                      <.input
                        field={@settings_form[:port_scan_unique_ports_threshold]}
                        type="number"
                        label="Unique ports threshold"
                      />
                    </div>
                  </div>
                </div>

                <div class="mt-4 flex justify-end">
                  <.ui_button type="submit" size="sm" variant="primary">Save Settings</.ui_button>
                </div>
              </.form>
            </div>

            <div class="flex items-center justify-between">
              <h2 class="text-sm font-semibold">Local CIDRs</h2>
              <.ui_button navigate={~p"/settings/flows/new"} size="sm" variant="primary">
                Add CIDR
              </.ui_button>
            </div>

            <div class="sr-ui-table-shell">
              <table class={ui_table_class()}>
                <thead>
                  <tr>
                    <th>Partition</th>
                    <th>Label</th>
                    <th>CIDR</th>
                    <th>Map Anchor</th>
                    <th>Status</th>
                    <th class="text-right">Actions</th>
                  </tr>
                </thead>
                <tbody>
                  <%= for cidr <- @cidrs do %>
                    <tr id={"cidr-#{cidr.id}"}>
                      <td class="font-mono text-xs">{cidr.partition || "*"}</td>
                      <td>{cidr.label || ""}</td>
                      <td class="font-mono text-xs">{cidr.cidr}</td>
                      <td class="text-xs">
                        <%= if location_anchor_configured?(cidr) do %>
                          <div class="font-medium">
                            {cidr.location_label || cidr.label || "Pinned site"}
                          </div>
                          <div class="font-mono text-sr-muted">
                            {format_coordinate(cidr.latitude)}, {format_coordinate(cidr.longitude)}
                          </div>
                        <% else %>
                          <span class="text-sr-muted">not anchored</span>
                        <% end %>
                      </td>
                      <td>
                        <.ui_badge
                          size="sm"
                          variant={if(cidr.enabled, do: "success", else: "ghost")}
                        >
                          {if(cidr.enabled, do: "enabled", else: "disabled")}
                        </.ui_badge>
                      </td>
                      <td class="text-right space-x-2">
                        <.ui_button
                          navigate={~p"/settings/flows/#{cidr.id}/edit"}
                          size="xs"
                          variant="neutral"
                        >
                          Edit
                        </.ui_button>
                        <.ui_button
                          type="button"
                          phx-click="delete"
                          phx-value-id={cidr.id}
                          data-confirm="Delete this CIDR?"
                          size="xs"
                          variant="ghost"
                          class="text-error"
                        >
                          Delete
                        </.ui_button>
                      </td>
                    </tr>
                  <% end %>
                  <%= if Enum.empty?(@cidrs) do %>
                    <tr>
                      <td colspan="6" class="text-sm text-sr-muted">
                        No CIDRs configured yet.
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>

            <div class="flex items-center justify-between pt-2">
              <h2 class="text-sm font-semibold">Application Classification Rules</h2>
              <.ui_button navigate={~p"/settings/flows/app-rules/new"} size="sm" variant="primary">
                Add Rule
              </.ui_button>
            </div>

            <div class="sr-ui-table-shell">
              <table class={ui_table_class()}>
                <thead>
                  <tr>
                    <th>Partition</th>
                    <th>App</th>
                    <th>Proto</th>
                    <th>Dst Port</th>
                    <th>Src Port</th>
                    <th>CIDRs</th>
                    <th>Priority</th>
                    <th>Status</th>
                    <th class="text-right">Actions</th>
                  </tr>
                </thead>
                <tbody>
                  <%= for rule <- @app_rules do %>
                    <tr id={"app-rule-#{rule.id}"}>
                      <td class="font-mono text-xs">{rule.partition || "*"}</td>
                      <td class="font-mono text-xs">{rule.app_label}</td>
                      <td class="font-mono text-xs">{rule.protocol_num || "*"}</td>
                      <td class="font-mono text-xs">{rule.dst_port || "*"}</td>
                      <td class="font-mono text-xs">{rule.src_port || "*"}</td>
                      <td class="font-mono text-xs">
                        <span :if={rule.src_cidr}>src:{rule.src_cidr}</span>
                        <span :if={rule.dst_cidr} class={if(rule.src_cidr, do: "ml-2", else: "")}>
                          dst:{rule.dst_cidr}
                        </span>
                        <span :if={is_nil(rule.src_cidr) and is_nil(rule.dst_cidr)}>*</span>
                      </td>
                      <td class="font-mono text-xs">{rule.priority}</td>
                      <td>
                        <.ui_badge
                          size="sm"
                          variant={if(rule.enabled, do: "success", else: "ghost")}
                        >
                          {if(rule.enabled, do: "enabled", else: "disabled")}
                        </.ui_badge>
                      </td>
                      <td class="text-right space-x-2">
                        <.ui_button
                          navigate={~p"/settings/flows/app-rules/#{rule.id}/edit"}
                          size="xs"
                          variant="neutral"
                        >
                          Edit
                        </.ui_button>
                        <.ui_button
                          type="button"
                          phx-click="delete_rule"
                          phx-value-id={rule.id}
                          data-confirm="Delete this rule?"
                          size="xs"
                          variant="ghost"
                          class="text-error"
                        >
                          Delete
                        </.ui_button>
                      </td>
                    </tr>
                  <% end %>
                  <%= if Enum.empty?(@app_rules) do %>
                    <tr>
                      <td colspan="9" class="text-sm text-sr-muted">
                        No app rules configured yet.
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>
          </section>

          <section class="space-y-4">
            <div class="rounded-xl border border-sr-line bg-sr-surface p-4">
              <h2 class="text-sm font-semibold">Directionality</h2>
              <p class="text-xs text-sr-muted mt-1">
                Flows are labeled using the configured CIDRs:
              </p>
              <ul class="mt-3 text-xs text-sr-ink/90 list-disc pl-5 space-y-1">
                <li><span class="font-semibold">internal</span>: src and dst are local</li>
                <li><span class="font-semibold">outbound</span>: src is local, dst is not</li>
                <li><span class="font-semibold">inbound</span>: src is not local, dst is local</li>
                <li><span class="font-semibold">external</span>: neither is local</li>
              </ul>
              <div class="mt-4 rounded-lg bg-sr-subtle/60 p-3 text-xs">
                Partition scope: set <span class="font-mono">partition</span> to apply only to that
                partition; leave blank to apply globally.
              </div>
            </div>

            <%= if @form do %>
              <div class="rounded-xl border border-sr-line bg-sr-surface p-4">
                <h2 class="text-sm font-semibold">
                  <%= case @form_kind do %>
                    <% :app_rule -> %>
                      {if(@selected, do: "Edit App Rule", else: "Add App Rule")}
                    <% _ -> %>
                      {if(@selected, do: "Edit CIDR", else: "Add CIDR")}
                  <% end %>
                </h2>

                <.form
                  for={@form}
                  id={
                    if(@form_kind == :app_rule,
                      do: "netflow-app-rule-form",
                      else: "netflow-cidr-form"
                    )
                  }
                  phx-change="validate"
                  phx-submit="save"
                >
                  <div class="space-y-3 mt-3">
                    <%= if @form_kind == :app_rule do %>
                      <.input field={@form[:partition]} type="text" label="Partition (optional)" />
                      <.input
                        field={@form[:app_label]}
                        type="text"
                        label="App label"
                        placeholder="github"
                      />
                      <.input field={@form[:priority]} type="number" label="Priority" />
                      <.input field={@form[:enabled]} type="checkbox" label="Enabled" />

                      <div class="grid grid-cols-1 gap-3 sm:grid-cols-3">
                        <.input
                          field={@form[:protocol_num]}
                          type="number"
                          label="Protocol #"
                          placeholder="6"
                        />
                        <.input
                          field={@form[:dst_port]}
                          type="number"
                          label="Dst port"
                          placeholder="443"
                        />
                        <.input
                          field={@form[:src_port]}
                          type="number"
                          label="Src port"
                          placeholder=""
                        />
                      </div>

                      <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
                        <.input
                          field={@form[:src_cidr]}
                          type="text"
                          label="Src CIDR (optional)"
                          placeholder="10.0.0.0/8"
                        />
                        <.input
                          field={@form[:dst_cidr]}
                          type="text"
                          label="Dst CIDR (optional)"
                          placeholder="140.82.112.0/20"
                        />
                      </div>

                      <.input field={@form[:notes]} type="textarea" label="Notes (optional)" />
                    <% else %>
                      <.input field={@form[:partition]} type="text" label="Partition (optional)" />
                      <.input field={@form[:label]} type="text" label="Label (optional)" />
                      <.input field={@form[:cidr]} type="text" label="CIDR" placeholder="10.0.0.0/8" />
                      <div class="rounded-lg border border-sr-line bg-sr-subtle/40 p-3">
                        <div class="text-xs font-semibold">Map Anchor (optional)</div>
                        <div class="mt-1 text-xs text-sr-muted">
                          Pin private/local flow endpoints to a real site on the NetFlow map.
                        </div>
                        <div class="mt-3 grid grid-cols-1 gap-3">
                          <.input
                            field={@form[:location_label]}
                            type="text"
                            label="Location label"
                            placeholder="farm01 - Carver, MN"
                          />
                          <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
                            <.input
                              field={@form[:latitude]}
                              type="number"
                              label="Latitude"
                              step="0.000001"
                              min="-90"
                              max="90"
                              placeholder="44.7633"
                            />
                            <.input
                              field={@form[:longitude]}
                              type="number"
                              label="Longitude"
                              step="0.000001"
                              min="-180"
                              max="180"
                              placeholder="-93.6258"
                            />
                          </div>
                          <%= if mapbox_picker_enabled?(@mapbox) do %>
                            <div>
                              <div class="text-xs font-medium">Click the map to set coordinates</div>
                              <div
                                id="netflow-cidr-map-picker"
                                phx-hook="MapboxLocationPicker"
                                phx-update="ignore"
                                class="mt-2 h-56 w-full overflow-hidden rounded-lg border border-sr-line"
                                data-enabled="true"
                                data-access-token={@mapbox.access_token}
                                data-style={@mapbox.style_light}
                                data-lat={form_coord(@form[:latitude])}
                                data-lng={form_coord(@form[:longitude])}
                              >
                              </div>
                            </div>
                          <% else %>
                            <p class="text-xs text-sr-muted">
                              Configure Mapbox under Settings → Integrations to pick a point on the
                              map instead of typing coordinates.
                            </p>
                          <% end %>
                        </div>
                      </div>
                      <.input field={@form[:enabled]} type="checkbox" label="Enabled" />
                    <% end %>
                  </div>

                  <div class="mt-5 flex items-center justify-between">
                    <.ui_button navigate={~p"/settings/flows"} size="sm" variant="ghost">
                      Cancel
                    </.ui_button>
                    <.ui_button type="submit" size="sm" variant="primary">Save</.ui_button>
                  </div>
                </.form>
              </div>
            <% else %>
              <div class="rounded-xl border border-sr-line bg-sr-surface p-4">
                <h2 class="text-sm font-semibold">Add CIDRs</h2>
                <p class="text-xs text-sr-muted mt-1">
                  Use the button on the left to add local networks for directionality tagging and
                  optional NetFlow map anchors.
                </p>
              </div>
            <% end %>
          </section>
        </div>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp load_cidrs(scope) do
    query =
      NetflowLocalCidr
      |> Ash.Query.for_read(:list, %{})
      |> Ash.Query.sort(enabled: :desc, partition: :asc, cidr: :asc)

    case Ash.read(query, scope: scope) do
      {:ok, %Keyset{} = page} -> page.results
      {:ok, rows} when is_list(rows) -> rows
      _ -> []
    end
  end

  defp load_app_rules(scope) do
    query =
      NetflowAppClassificationRule
      |> Ash.Query.for_read(:list, %{})
      |> Ash.Query.sort(enabled: :desc, priority: :desc, partition: :asc, app_label: :asc)

    case Ash.read(query, scope: scope) do
      {:ok, %Keyset{} = page} -> page.results
      {:ok, rows} when is_list(rows) -> rows
      _ -> []
    end
  end

  defp get_cidr(scope, id) do
    query =
      NetflowLocalCidr
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(id == ^id)

    case Ash.read_one(query, scope: scope) do
      {:ok, record} -> record
      _ -> nil
    end
  end

  defp get_app_rule(scope, id) do
    query =
      NetflowAppClassificationRule
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(id == ^id)

    case Ash.read_one(query, scope: scope) do
      {:ok, record} -> record
      _ -> nil
    end
  end

  defp load_settings(scope) do
    user = scope.user

    case NetflowSettings.get_settings(actor: user) do
      {:ok, %NetflowSettings{} = settings} ->
        settings

      _ ->
        # In case the default row hasn't been created in this environment yet.
        case NetflowSettings.create(%{}, actor: user) do
          {:ok, %NetflowSettings{} = settings} -> settings
          _ -> nil
        end
    end
  end

  defp settings_to_form(nil), do: nil

  defp settings_to_form(%NetflowSettings{} = settings) do
    # Build a plain form-like map for settings; we only persist on submit.
    to_form(
      %{
        "geoip_enabled" => truthy(settings.geoip_enabled),
        "ipinfo_enabled" => truthy(settings.ipinfo_enabled),
        "ipinfo_base_url" => settings.ipinfo_base_url || "https://api.ipinfo.io",
        "threat_intel_enabled" => truthy(settings.threat_intel_enabled),
        "threat_intel_feed_urls" => settings.threat_intel_feed_urls || [],
        "anomaly_enabled" => truthy(settings.anomaly_enabled),
        "anomaly_baseline_window_seconds" => to_string(settings.anomaly_baseline_window_seconds || 604_800),
        "anomaly_threshold_percent" => to_string(settings.anomaly_threshold_percent || 300),
        "port_scan_enabled" => truthy(settings.port_scan_enabled),
        "port_scan_window_seconds" => to_string(settings.port_scan_window_seconds || 300),
        "port_scan_unique_ports_threshold" => to_string(settings.port_scan_unique_ports_threshold || 50)
      },
      as: "settings"
    )
  end

  defp merge_settings_form(form, params) do
    # Phoenix form struct has `.source`; we merge incoming params into it for re-render.
    merged = Map.merge(form.source, params || %{})

    to_form(merged, as: "settings")
  end

  defp build_settings_update_params(params) when is_map(params) do
    feed_urls =
      params
      |> Map.get("threat_intel_feed_urls_text", "")
      |> to_string()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    base = %{
      geoip_enabled: truthy_param?(Map.get(params, "geoip_enabled")),
      ipinfo_enabled: truthy_param?(Map.get(params, "ipinfo_enabled")),
      ipinfo_base_url: params |> Map.get("ipinfo_base_url") |> to_string() |> String.trim(),
      threat_intel_enabled: truthy_param?(Map.get(params, "threat_intel_enabled")),
      threat_intel_feed_urls: feed_urls,
      anomaly_enabled: truthy_param?(Map.get(params, "anomaly_enabled")),
      anomaly_baseline_window_seconds: to_int(Map.get(params, "anomaly_baseline_window_seconds"), 604_800),
      anomaly_threshold_percent: to_int(Map.get(params, "anomaly_threshold_percent"), 300),
      port_scan_enabled: truthy_param?(Map.get(params, "port_scan_enabled")),
      port_scan_window_seconds: to_int(Map.get(params, "port_scan_window_seconds"), 300),
      port_scan_unique_ports_threshold: to_int(Map.get(params, "port_scan_unique_ports_threshold"), 50),
      clear_ipinfo_api_key: truthy_param?(Map.get(params, "clear_ipinfo_api_key"))
    }

    api_key = Map.get(params, "ipinfo_api_key")

    if is_binary(api_key) and String.trim(api_key) != "" do
      Map.put(base, :ipinfo_api_key, String.trim(api_key))
    else
      base
    end
  end

  defp build_settings_update_params(_), do: %{}

  defp truthy(true), do: true
  defp truthy("true"), do: true
  defp truthy("1"), do: true
  defp truthy(_), do: false

  defp truthy_param?(true), do: true
  defp truthy_param?("true"), do: true
  defp truthy_param?("1"), do: true
  defp truthy_param?("on"), do: true
  defp truthy_param?(_), do: false

  defp ipinfo_token_present?(%NetflowSettings{ipinfo_api_key_present: true}), do: true
  defp ipinfo_token_present?(%NetflowSettings{}), do: false
  defp ipinfo_token_present?(_), do: false

  defp location_anchor_configured?(%{latitude: latitude, longitude: longitude}) do
    is_number(latitude) and is_number(longitude)
  end

  defp location_anchor_configured?(_), do: false

  defp format_coordinate(value) when is_float(value), do: :erlang.float_to_binary(value, decimals: 5)
  defp format_coordinate(value) when is_integer(value), do: Integer.to_string(value)
  defp format_coordinate(_), do: "—"

  defp to_int(nil, default), do: default
  defp to_int("", default), do: default

  defp to_int(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp to_int(value, _default) when is_integer(value), do: value
  defp to_int(_value, default), do: default

  defp format_ash_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{message: message} -> message
      _ -> "Validation error"
    end)
  end

  defp format_ash_error(_), do: "Unexpected error"

  defp load_mapbox(scope) do
    user = scope && Map.get(scope, :user)

    case MapboxSettings.get_settings(actor: user) do
      {:ok, %MapboxSettings{} = settings} ->
        token = settings.access_token

        %{
          enabled: settings.enabled == true,
          access_token: token,
          style_light: settings.style_light || "mapbox://styles/mapbox/light-v11",
          style_dark: settings.style_dark || "mapbox://styles/mapbox/dark-v11"
        }

      _ ->
        %{
          enabled: false,
          access_token: nil,
          style_light: "mapbox://styles/mapbox/light-v11",
          style_dark: "mapbox://styles/mapbox/dark-v11"
        }
    end
  end

  defp mapbox_picker_enabled?(%{enabled: true, access_token: token}) when is_binary(token) do
    String.trim(token) != ""
  end

  defp mapbox_picker_enabled?(_), do: false

  defp form_coord(%Phoenix.HTML.FormField{value: value}) do
    cond do
      is_number(value) -> value
      is_binary(value) and String.trim(value) != "" -> value
      true -> ""
    end
  end

  defp form_coord(_), do: ""

  defp stringify_form_params(params) when is_map(params) do
    Map.new(params, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end
end
