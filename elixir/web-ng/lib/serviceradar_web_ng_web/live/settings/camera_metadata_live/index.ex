defmodule ServiceRadarWebNGWeb.Settings.CameraMetadataLive.Index do
  @moduledoc """
  Operator settings surface for external camera stream-metadata integrations
  (such as Shopify POS and generic webhook feeds), terminal-to-camera stream
  mappings, and recent event-to-video link diagnostics.

  All integration persistence and provider-specific webhook verification live in
  the configured Vantage service behind `vantage.rpc.stream_metadata_config.v1`;
  this LiveView provides the generic operator UI and camera/profile pickers.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.CameraRecordingSettings
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNG.Vantage.Client, as: VantageClient
  alias ServiceRadarWebNGWeb.Settings.Shell

  @path "/settings/cameras/metadata"
  @view_permissions [
    "settings.recording.view",
    "settings.recording.manage",
    "settings.recording.operate"
  ]

  @provider_options [
    {"Shopify POS (HMAC-SHA256)", "shopify_pos"},
    {"Generic Webhook v1 (Bearer token)", "generic_v1"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]

    if scope != nil and RBAC.can_any?(scope, @view_permissions) do
      socket =
        socket
        |> assign(:page_title, "Stream Metadata & POS")
        |> assign(:current_path, @path)
        |> assign(:can_manage?, RBAC.can?(scope, "settings.recording.manage"))
        |> assign(:available?, false)
        |> assign(:loading?, true)
        |> assign(:error_message, nil)
        |> assign(:settings, %{"tenant_id" => "", "publish" => false, "retry_seconds" => 3600})
        |> assign(:integrations, [])
        |> assign(:recent_events, [])
        |> assign(:unmapped_terminals, [])
        |> assign(:generated_token, nil)
        |> assign(:generated_token_integration, nil)
        |> assign(:rotating_secret_id, nil)
        |> assign(:rotate_secret_value, "")
        |> assign(:sources, [])
        |> assign(:camera_name_by_id, %{})
        |> assign(:profiles_by_camera, %{})
        |> assign(:selected_camera_id, nil)
        |> assign(:settings_form, build_settings_form(%{}))
        |> assign(:integration_form, default_integration_form())
        |> assign(:mapping_form, default_mapping_form())

      if connected?(socket) do
        {:ok, socket |> load_cameras() |> load_remote_state()}
      else
        {:ok, assign(socket, :loading?, false)}
      end
    else
      {:ok,
       socket
       |> put_flash(:error, "Not authorized to view stream metadata settings")
       |> redirect(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    camera_id = params |> Map.get("camera_source_id", "") |> String.trim()

    if camera_id == "" do
      {:noreply, socket}
    else
      {:noreply, select_mapping_camera(socket, camera_id)}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> load_cameras() |> load_remote_state()}
  end

  def handle_event("dismiss_generated_token", _params, socket) do
    {:noreply,
     socket
     |> assign(:generated_token, nil)
     |> assign(:generated_token_integration, nil)}
  end

  def handle_event("validate_settings", %{"settings" => params}, socket) do
    {:noreply, assign(socket, :settings_form, build_settings_form(params))}
  end

  def handle_event("save_settings", %{"settings" => params}, socket) do
    if socket.assigns.can_manage? do
      payload = %{
        "action" => "update_settings",
        "tenant_id" => Map.get(params, "tenant_id", ""),
        "publish" => parse_checkbox(Map.get(params, "publish")),
        "retry_seconds" => parse_int(Map.get(params, "retry_seconds"), 3600)
      }

      run_config_mutation(socket, payload, "Deployment stream metadata settings saved")
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to update settings")}
    end
  end

  def handle_event("validate_integration", %{"integration" => params}, socket) do
    prev_provider = socket.assigns.integration_form.params["provider"]
    next_provider = Map.get(params, "provider", "shopify_pos")

    params =
      if prev_provider == next_provider do
        params
      else
        default_unc = if next_provider == "shopify_pos", do: "1000000", else: "50000"
        Map.put(params, "default_time_uncertainty_us", default_unc)
      end

    {:noreply, assign(socket, :integration_form, to_form(params, as: :integration))}
  end

  def handle_event("save_integration", %{"integration" => params}, socket) do
    if socket.assigns.can_manage? do
      integration_id = params |> Map.get("id", "") |> String.trim()

      payload = %{
        "action" => "upsert_integration",
        "id" => integration_id,
        "name" => params |> Map.get("name", "") |> String.trim(),
        "provider" => Map.get(params, "provider", "shopify_pos"),
        "enabled" => parse_checkbox(Map.get(params, "enabled")),
        "signing_secret" => Map.get(params, "signing_secret", ""),
        "default_time_uncertainty_us" => parse_int(Map.get(params, "default_time_uncertainty_us"), 1_000_000)
      }

      case VantageClient.stream_metadata_config(payload) do
        {:ok, state} ->
          token = Map.get(state, "generated_token")

          {:noreply,
           socket
           |> apply_remote_state(state)
           |> assign(:integration_form, default_integration_form())
           |> assign(:generated_token, token)
           |> assign(:generated_token_integration, if(is_binary(token), do: integration_id))
           |> put_flash(:info, "Integration #{integration_id} saved")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save integration: #{human_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to manage integrations")}
    end
  end

  def handle_event("toggle_integration", %{"id" => id, "enabled" => enabled_str}, socket) do
    if socket.assigns.can_manage? do
      case Enum.find(socket.assigns.integrations, &(&1["id"] == id)) do
        nil ->
          {:noreply, put_flash(socket, :error, "Integration not found")}

        integration ->
          payload = %{
            "action" => "upsert_integration",
            "id" => id,
            "name" => integration["name"] || id,
            "provider" => integration["provider"] || "generic_v1",
            "enabled" => enabled_str == "true",
            "default_time_uncertainty_us" => integration["default_time_uncertainty_us"] || 50_000
          }

          run_config_mutation(socket, payload, "Integration #{id} updated")
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to manage integrations")}
    end
  end

  def handle_event("rotate_bearer_token", %{"id" => id}, socket) do
    if socket.assigns.can_manage? do
      case VantageClient.stream_metadata_config(%{"action" => "rotate_secret", "id" => id}) do
        {:ok, state} ->
          token = Map.get(state, "generated_token")

          {:noreply,
           socket
           |> apply_remote_state(state)
           |> assign(:generated_token, token)
           |> assign(:generated_token_integration, id)
           |> put_flash(:info, "Rotated Bearer token for #{id}")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to rotate token: #{human_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to rotate secrets")}
    end
  end

  def handle_event("open_rotate_secret", %{"id" => id}, socket) do
    {:noreply, socket |> assign(:rotating_secret_id, id) |> assign(:rotate_secret_value, "")}
  end

  def handle_event("cancel_rotate_secret", _params, socket) do
    {:noreply, socket |> assign(:rotating_secret_id, nil) |> assign(:rotate_secret_value, "")}
  end

  def handle_event("submit_rotate_secret", %{"rotate" => %{"id" => id, "signing_secret" => secret}}, socket) do
    if socket.assigns.can_manage? do
      payload = %{
        "action" => "rotate_secret",
        "id" => id,
        "signing_secret" => String.trim(secret)
      }

      case VantageClient.stream_metadata_config(payload) do
        {:ok, state} ->
          {:noreply,
           socket
           |> apply_remote_state(state)
           |> assign(:rotating_secret_id, nil)
           |> assign(:rotate_secret_value, "")
           |> put_flash(:info, "Updated signing secret for #{id}")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to update signing secret: #{human_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to rotate secrets")}
    end
  end

  def handle_event("delete_integration", %{"id" => id}, socket) do
    if socket.assigns.can_manage? do
      run_config_mutation(
        socket,
        %{"action" => "delete_integration", "id" => id},
        "Deleted integration #{id}"
      )
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to delete integrations")}
    end
  end

  def handle_event("prefill_unmapped", %{"integration" => integration_id, "terminal" => terminal_ref}, socket) do
    params =
      socket.assigns.mapping_form.params
      |> Map.put("integration_id", integration_id)
      |> Map.put("terminal_ref", terminal_ref)

    {:noreply, assign(socket, :mapping_form, to_form(params, as: :mapping))}
  end

  def handle_event("validate_mapping", %{"mapping" => params}, socket) do
    camera_id = params |> Map.get("camera_source_id", "") |> String.trim()
    socket = ensure_profiles_loaded(socket, camera_id)

    params = maybe_select_first_profile(params, socket.assigns.profiles_by_camera, camera_id)
    {:noreply, assign(socket, :mapping_form, to_form(params, as: :mapping))}
  end

  def handle_event("save_mapping", %{"mapping" => params}, socket) do
    if socket.assigns.can_manage? do
      payload = %{
        "action" => "create_mapping",
        "integration_id" => params |> Map.get("integration_id", "") |> String.trim(),
        "terminal_ref" => params |> Map.get("terminal_ref", "") |> String.trim(),
        "camera_source_id" => params |> Map.get("camera_source_id", "") |> String.trim(),
        "stream_profile_id" => params |> Map.get("stream_profile_id", "") |> String.trim(),
        "conversion_uncertainty_us" => parse_int(Map.get(params, "conversion_uncertainty_us"), 2_000)
      }

      case VantageClient.stream_metadata_config(payload) do
        {:ok, state} ->
          next_form =
            socket.assigns.mapping_form.params
            |> Map.put("terminal_ref", "")
            |> to_form(as: :mapping)

          {:noreply,
           socket
           |> apply_remote_state(state)
           |> assign(:mapping_form, next_form)
           |> put_flash(:info, "Terminal-to-camera mapping saved")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save mapping: #{human_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to manage mappings")}
    end
  end

  def handle_event("delete_mapping", %{"id" => id}, socket) do
    if socket.assigns.can_manage? do
      run_config_mutation(
        socket,
        %{"action" => "delete_mapping", "id" => id},
        "Terminal mapping removed"
      )
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to remove mappings")}
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:provider_options, @provider_options)
      |> assign(:db_integrations, Enum.filter(assigns.integrations, &(&1["source"] == "db")))
      |> assign(:all_mappings, flatten_mappings(assigns.integrations))
      |> assign(:selected_mapping_profiles, selected_mapping_profiles(assigns))
      |> assign(:endpoint_base_url, endpoint_base_url())

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      shell={:operations}
    >
      <Shell.settings_chrome
        current_path={@current_path}
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="space-y-6">
          <section class="flex flex-wrap items-start justify-between gap-4">
            <div class="space-y-1.5">
              <p class="text-sm font-medium text-sr-brand">Camera Recording</p>
              <h1 class="text-2xl font-semibold tracking-normal">Stream Metadata &amp; POS</h1>
              <p class="max-w-3xl text-sm text-sr-ink/65">
                Receive Shopify POS or generic webhook events on your deployment&apos;s public
                endpoint, map register terminals to recorded camera streams, and inspect live
                event-to-video linking.
              </p>
            </div>
            <div class="flex items-center gap-2">
              <.link navigate={~p"/settings/recording"} class="sr-ops-button text-xs">
                Recording &amp; storage
              </.link>
              <.ui_button
                id="stream-metadata-refresh"
                type="button"
                phx-click="refresh"
                size="sm"
                variant="neutral"
              >
                <.icon name="hero-arrow-path" class="size-4" /> Refresh
              </.ui_button>
            </div>
          </section>

          <div
            :if={@error_message}
            id="stream-metadata-unavailable"
            role="status"
            class="rounded-lg border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-sr-ink"
          >
            <div class="font-medium">Stream metadata management is unavailable</div>
            <p class="mt-1 text-xs text-sr-ink/75">{@error_message}</p>
          </div>

          <div
            :if={is_binary(@generated_token) and @generated_token != ""}
            id="stream-metadata-generated-token"
            role="status"
            class="rounded-lg border border-emerald-500/40 bg-emerald-500/10 p-4 space-y-2"
          >
            <div class="flex items-center justify-between gap-2">
              <div class="text-sm font-semibold text-sr-ink">
                Bearer token generated for
                <span class="font-mono">{@generated_token_integration}</span>
              </div>
              <.ui_button
                type="button"
                phx-click="dismiss_generated_token"
                size="xs"
                variant="ghost"
              >
                Dismiss
              </.ui_button>
            </div>
            <p class="text-xs text-sr-ink/75">
              Copy this token now — only its SHA-256 digest is stored, so it cannot be shown again.
              Send it in <code class="font-mono">Authorization: Bearer &lt;token&gt;</code>.
            </p>
            <pre class="overflow-x-auto rounded border border-sr-line bg-sr-bg px-3 py-2 font-mono text-xs text-sr-ink select-all">{@generated_token}</pre>
          </div>

          <div :if={@available?} class="space-y-6">
            <%!-- 1. Deployment Settings --%>
            <section class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-4">
              <div>
                <h2 class="text-base font-semibold">Deployment Settings</h2>
                <p class="text-xs text-sr-muted">
                  Controls tenant attribution, link retry window, and whether correlated events are
                  published to <code class="font-mono">video.metadata.v1</code> for Integrity signing.
                </p>
              </div>
              <.form
                for={@settings_form}
                as={:settings}
                id="stream-metadata-settings-form"
                phx-change="validate_settings"
                phx-submit="save_settings"
                class="grid grid-cols-1 gap-4 md:grid-cols-3 items-end"
              >
                <.input
                  field={@settings_form[:tenant_id]}
                  type="text"
                  label="Tenant ID"
                  placeholder="00000000-0000-4000-8000-000000000001"
                  disabled={!@can_manage?}
                />
                <.input
                  field={@settings_form[:retry_seconds]}
                  type="number"
                  label="Link retry window (seconds)"
                  min="1"
                  max="86400"
                  disabled={!@can_manage?}
                />
                <div class="flex flex-wrap items-center justify-between gap-3">
                  <.input
                    field={@settings_form[:publish]}
                    type="checkbox"
                    label="Publish to Integrity (video.metadata.v1)"
                    disabled={!@can_manage?}
                  />
                  <.ui_button
                    :if={@can_manage?}
                    id="save-stream-metadata-settings"
                    type="submit"
                    size="sm"
                    variant="primary"
                  >
                    Save
                  </.ui_button>
                </div>
              </.form>
            </section>

            <%!-- 2. Webhook Integrations --%>
            <section class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-4">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <div>
                  <h2 class="text-base font-semibold">Inbound Webhook Integrations</h2>
                  <p class="text-xs text-sr-muted">
                    Register a Shopify POS webhook secret or a generic
                    <code class="font-mono">vantage.pos.event.v1</code>
                    Bearer token, then point your POS provider at the integration&apos;s webhook URL.
                  </p>
                </div>
                <span class="text-xs text-sr-muted">{length(@integrations)} configured</span>
              </div>

              <div
                :if={@integrations == []}
                class="rounded border border-dashed border-sr-line p-4 text-xs text-sr-muted"
              >
                No webhook integrations configured yet. Add one below to generate a public callback URL.
              </div>

              <div :if={@integrations != []} class="space-y-3">
                <div
                  :for={integration <- @integrations}
                  id={"integration-row-#{integration["id"]}"}
                  class="rounded-lg border border-sr-line bg-sr-bg/40 p-3 space-y-2.5"
                >
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <div class="flex flex-wrap items-center gap-2">
                      <span class="font-semibold text-sm text-sr-ink">{integration["name"]}</span>
                      <code class="rounded bg-sr-surface px-1.5 py-0.5 text-xs font-mono text-sr-ink/80">
                        {integration["id"]}
                      </code>
                      <span class="rounded-full border border-sr-line px-2 py-0.5 text-[11px] text-sr-ink/80">
                        {provider_label(integration["provider"])}
                      </span>
                      <span class={[
                        "rounded-full px-2 py-0.5 text-[11px] font-medium",
                        if(integration["enabled"],
                          do: "bg-emerald-500/15 text-emerald-400",
                          else: "bg-zinc-500/20 text-sr-muted"
                        )
                      ]}>
                        {if integration["enabled"], do: "Enabled", else: "Disabled"}
                      </span>
                      <span
                        :if={integration["source"] == "env"}
                        class="rounded-full bg-amber-500/15 px-2 py-0.5 text-[11px] text-amber-300"
                      >
                        Env bootstrap (read-only)
                      </span>
                    </div>

                    <div
                      :if={@can_manage? and integration["source"] == "db"}
                      class="flex flex-wrap items-center gap-1.5"
                    >
                      <.ui_button
                        type="button"
                        size="xs"
                        variant="outline"
                        phx-click="toggle_integration"
                        phx-value-id={integration["id"]}
                        phx-value-enabled={to_string(!integration["enabled"])}
                      >
                        {if integration["enabled"], do: "Disable", else: "Enable"}
                      </.ui_button>
                      <.ui_button
                        :if={integration["provider"] == "generic_v1"}
                        type="button"
                        size="xs"
                        variant="outline"
                        phx-click="rotate_bearer_token"
                        phx-value-id={integration["id"]}
                      >
                        Rotate token
                      </.ui_button>
                      <.ui_button
                        :if={integration["provider"] == "shopify_pos"}
                        type="button"
                        size="xs"
                        variant="outline"
                        phx-click="open_rotate_secret"
                        phx-value-id={integration["id"]}
                      >
                        Update secret
                      </.ui_button>
                      <.ui_button
                        type="button"
                        size="xs"
                        variant="ghost"
                        phx-click="delete_integration"
                        phx-value-id={integration["id"]}
                        data-confirm={"Delete integration #{integration["id"]} and its terminal mappings?"}
                      >
                        Delete
                      </.ui_button>
                    </div>
                  </div>

                  <div class="grid grid-cols-1 gap-2 text-xs md:grid-cols-2">
                    <div>
                      <span class="text-sr-muted">Webhook URL:</span>
                      <code class="ml-1 rounded bg-sr-surface px-1.5 py-0.5 font-mono text-[11px] text-sr-ink select-all">
                        {webhook_url(@endpoint_base_url, integration["id"])}
                      </code>
                    </div>
                    <div class="flex flex-wrap gap-3 text-sr-muted">
                      <span>
                        Secret:
                        <span class="font-mono text-sr-ink">
                          {integration["secret_hint"] ||
                            if(integration["has_secret"], do: "configured", else: "unset")}
                        </span>
                      </span>
                      <span>
                        Default uncertainty:
                        <span class="font-mono text-sr-ink">
                          {format_uncertainty(integration["default_time_uncertainty_us"])}
                        </span>
                      </span>
                    </div>
                  </div>

                  <div
                    :if={@rotating_secret_id == integration["id"]}
                    class="rounded border border-sr-line bg-sr-surface p-3"
                  >
                    <.form
                      for={
                        to_form(
                          %{"id" => integration["id"], "signing_secret" => @rotate_secret_value},
                          as: :rotate
                        )
                      }
                      phx-submit="submit_rotate_secret"
                      class="flex flex-wrap items-end gap-2"
                    >
                      <input type="hidden" name="rotate[id]" value={integration["id"]} />
                      <div class="min-w-[260px] flex-1">
                        <label class="block text-xs font-medium text-sr-ink/80 mb-1">
                          New Shopify Webhook Signing Secret
                        </label>
                        <input
                          type="password"
                          name="rotate[signing_secret]"
                          required
                          placeholder="Paste new Shopify webhook signing secret"
                          class="w-full rounded border border-sr-line bg-sr-bg px-2.5 py-1.5 text-xs text-sr-ink"
                        />
                      </div>
                      <.ui_button type="submit" size="xs" variant="primary">Save secret</.ui_button>
                      <.ui_button
                        type="button"
                        size="xs"
                        variant="ghost"
                        phx-click="cancel_rotate_secret"
                      >
                        Cancel
                      </.ui_button>
                    </.form>
                  </div>
                </div>
              </div>

              <div :if={@can_manage?} class="border-t border-sr-line pt-4 space-y-3">
                <h3 class="text-sm font-semibold">Add Integration</h3>
                <.form
                  for={@integration_form}
                  as={:integration}
                  id="stream-metadata-integration-form"
                  phx-change="validate_integration"
                  phx-submit="save_integration"
                  class="grid grid-cols-1 gap-3 md:grid-cols-3"
                >
                  <.input
                    field={@integration_form[:id]}
                    type="text"
                    label="Integration ID"
                    placeholder="shopify-main"
                    required
                  />
                  <.input
                    field={@integration_form[:name]}
                    type="text"
                    label="Display Name"
                    placeholder="Flagship Store Shopify POS"
                    required
                  />
                  <.input
                    field={@integration_form[:provider]}
                    type="select"
                    label="Provider"
                    options={@provider_options}
                  />
                  <.input
                    field={@integration_form[:signing_secret]}
                    type="password"
                    label={
                      if(@integration_form[:provider].value == "shopify_pos",
                        do: "Shopify Webhook Signing Secret (required)",
                        else: "Bearer Token (leave blank to auto-generate)"
                      )
                    }
                    placeholder={
                      if(@integration_form[:provider].value == "shopify_pos",
                        do: "Paste signing secret from Shopify Admin -> Notifications -> Webhooks",
                        else: "Optional custom token"
                      )
                    }
                  />
                  <.input
                    field={@integration_form[:default_time_uncertainty_us]}
                    type="number"
                    label="Default clock uncertainty (microseconds)"
                    min="0"
                    max="60000000"
                  />
                  <div class="flex items-end justify-between gap-2">
                    <.input field={@integration_form[:enabled]} type="checkbox" label="Enabled" />
                    <.ui_button
                      id="create-stream-metadata-integration"
                      type="submit"
                      size="sm"
                      variant="primary"
                    >
                      Add Integration
                    </.ui_button>
                  </div>
                </.form>
                <p class="text-xs text-sr-muted">
                  For Shopify POS: subscribe <code class="font-mono">orders/paid</code>, <code class="font-mono">refunds/create</code>, and
                  <code class="font-mono">orders/cancelled</code>
                  to the integration&apos;s webhook URL
                  using JSON format.
                </p>
              </div>
            </section>

            <%!-- 3. Terminal-to-Camera Mappings --%>
            <section class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-4">
              <div>
                <h2 class="text-base font-semibold">Terminal-to-Camera Mappings</h2>
                <p class="text-xs text-sr-muted">
                  Associate POS registers or locations with recorded camera stream profiles. For
                  Shopify POS, map an exact register (<code class="font-mono">shopify_loc_&lt;id&gt;_dev_&lt;id&gt;</code>),
                  a store location (<code class="font-mono">shopify_loc_&lt;id&gt;</code>), or
                  <code class="font-mono">shopify_default</code>
                  / <code class="font-mono">all</code>.
                </p>
              </div>

              <div
                :if={@unmapped_terminals != [] and @can_manage?}
                id="unmapped-terminals-banner"
                class="rounded-lg border border-amber-500/35 bg-amber-500/10 p-3 space-y-2"
              >
                <div class="text-xs font-medium text-amber-200">
                  Unmapped terminals recently seen — click to prefill mapping form:
                </div>
                <div class="flex flex-wrap gap-2">
                  <button
                    :for={item <- @unmapped_terminals}
                    type="button"
                    phx-click="prefill_unmapped"
                    phx-value-integration={item["integration_id"]}
                    phx-value-terminal={item["terminal_ref"]}
                    class="rounded-full border border-amber-400/40 bg-amber-500/20 px-2.5 py-1 font-mono text-xs text-amber-100 hover:bg-amber-500/30"
                  >
                    {item["integration_id"]} · {item["terminal_ref"]}
                  </button>
                </div>
              </div>

              <div
                :if={@all_mappings == []}
                class="rounded border border-dashed border-sr-line p-4 text-xs text-sr-muted"
              >
                No terminal-to-camera mappings configured yet.
              </div>

              <div :if={@all_mappings != []} class="overflow-x-auto">
                <table class="w-full text-left text-xs">
                  <thead class="border-b border-sr-line text-sr-muted">
                    <tr>
                      <th class="py-2 pr-3 font-medium">Integration</th>
                      <th class="py-2 pr-3 font-medium">Terminal Ref</th>
                      <th class="py-2 pr-3 font-medium">Camera</th>
                      <th class="py-2 pr-3 font-medium">Stream Profile</th>
                      <th class="py-2 pr-3 font-medium">Uncertainty</th>
                      <th class="py-2 pr-3 font-medium">Source</th>
                      <th :if={@can_manage?} class="py-2 text-right font-medium">Action</th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-sr-line/60">
                    <tr :for={mapping <- @all_mappings}>
                      <td class="py-2 pr-3 font-mono">{mapping["integration_id"]}</td>
                      <td class="py-2 pr-3 font-mono text-sr-ink">{mapping["terminal_ref"]}</td>
                      <td class="py-2 pr-3">
                        <.link
                          navigate={
                            ~p"/cameras/#{mapping["camera_source_id"]}/recordings?mode=timeline"
                          }
                          class="text-sr-brand hover:underline"
                        >
                          {Map.get(
                            @camera_name_by_id,
                            mapping["camera_source_id"],
                            mapping["camera_source_id"]
                          )}
                        </.link>
                      </td>
                      <td class="py-2 pr-3 font-mono text-sr-muted">
                        {mapping["stream_profile_id"]}
                      </td>
                      <td class="py-2 pr-3 font-mono text-sr-muted">
                        {format_uncertainty(mapping["conversion_uncertainty_us"])}
                      </td>
                      <td class="py-2 pr-3">{mapping["source"]}</td>
                      <td :if={@can_manage?} class="py-2 text-right">
                        <.ui_button
                          :if={mapping["source"] == "db" and is_binary(mapping["id"])}
                          type="button"
                          size="xs"
                          variant="ghost"
                          phx-click="delete_mapping"
                          phx-value-id={mapping["id"]}
                        >
                          Remove
                        </.ui_button>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>

              <div :if={@can_manage?} class="border-t border-sr-line pt-4 space-y-3">
                <h3 class="text-sm font-semibold">Add Mapping</h3>
                <.form
                  for={@mapping_form}
                  as={:mapping}
                  id="stream-metadata-mapping-form"
                  phx-change="validate_mapping"
                  phx-submit="save_mapping"
                  class="grid grid-cols-1 gap-3 md:grid-cols-3"
                >
                  <.input
                    field={@mapping_form[:integration_id]}
                    type="select"
                    label="Integration"
                    options={Enum.map(@db_integrations, &{"#{&1["name"]} (#{&1["id"]})", &1["id"]})}
                    prompt="Select a DB-managed integration"
                  />
                  <.input
                    field={@mapping_form[:terminal_ref]}
                    type="text"
                    label="Terminal Ref"
                    placeholder="shopify_loc_12345_dev_1 or all"
                    required
                  />
                  <.input
                    field={@mapping_form[:camera_source_id]}
                    type="select"
                    label="Camera"
                    options={
                      Enum.map(
                        @sources,
                        &{CameraRecordingSettings.camera_source_option_label(&1), &1.id}
                      )
                    }
                    prompt="Select a camera"
                  />
                  <.input
                    field={@mapping_form[:stream_profile_id]}
                    type="select"
                    label="Stream Profile"
                    options={Enum.map(@selected_mapping_profiles, &{profile_option_label(&1), &1.id})}
                    prompt="Select a stream profile"
                  />
                  <.input
                    field={@mapping_form[:conversion_uncertainty_us]}
                    type="number"
                    label="Conversion uncertainty (microseconds)"
                    min="0"
                    max="60000000"
                  />
                  <div class="flex items-end justify-end">
                    <.ui_button
                      id="create-stream-metadata-mapping"
                      type="submit"
                      size="sm"
                      variant="primary"
                      disabled={@db_integrations == []}
                    >
                      Add Mapping
                    </.ui_button>
                  </div>
                </.form>
              </div>
            </section>

            <%!-- 4. Recent Inbound Events & Link Status --%>
            <section class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-3">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <div>
                  <h2 class="text-base font-semibold">Recent Inbound Events</h2>
                  <p class="text-xs text-sr-muted">
                    Latest verified webhook events and their recorded-video correlation status.
                  </p>
                </div>
                <span class="text-xs text-sr-muted">{length(@recent_events)} shown</span>
              </div>

              <div
                :if={@recent_events == []}
                class="rounded border border-dashed border-sr-line p-4 text-xs text-sr-muted"
              >
                No inbound events received yet.
              </div>

              <div :if={@recent_events != []} class="overflow-x-auto">
                <table class="w-full text-left text-xs">
                  <thead class="border-b border-sr-line text-sr-muted">
                    <tr>
                      <th class="py-2 pr-3 font-medium">Status</th>
                      <th class="py-2 pr-3 font-medium">Integration</th>
                      <th class="py-2 pr-3 font-medium">Terminal</th>
                      <th class="py-2 pr-3 font-medium">Event Type</th>
                      <th class="py-2 pr-3 font-medium">Occurred At</th>
                      <th class="py-2 text-right font-medium">Timeline</th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-sr-line/60">
                    <tr :for={event <- @recent_events}>
                      <td class="py-2 pr-3">
                        <span class={status_badge_class(event["status"])}>
                          {status_label(event["status"], event["reason"])}
                        </span>
                      </td>
                      <td class="py-2 pr-3 font-mono">{event["integration_id"]}</td>
                      <td class="py-2 pr-3 font-mono">{event["terminal_ref"]}</td>
                      <td class="py-2 pr-3">{event["event_type"]}</td>
                      <td class="py-2 pr-3 font-mono text-sr-muted">{event["occurred_at"]}</td>
                      <td class="py-2 text-right">
                        <.link
                          :if={is_binary(event["camera_source_id"])}
                          navigate={
                            ~p"/cameras/#{event["camera_source_id"]}/recordings?mode=timeline"
                          }
                          class="text-sr-brand hover:underline"
                        >
                          View on Timeline
                        </.link>
                        <span :if={!is_binary(event["camera_source_id"])} class="text-sr-muted">—</span>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </section>
          </div>
        </div>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp load_cameras(socket) do
    scope = socket.assigns.current_scope

    sources =
      case CameraRecordingSettings.list_camera_sources(scope) do
        {:ok, list} -> list
        _ -> []
      end

    name_by_id =
      Map.new(sources, fn source ->
        {source.id, CameraRecordingSettings.camera_source_option_label(source)}
      end)

    socket =
      socket
      |> assign(:sources, sources)
      |> assign(:camera_name_by_id, name_by_id)

    case {socket.assigns.selected_camera_id, sources} do
      {nil, [first | _]} -> select_mapping_camera(socket, first.id)
      {camera_id, _} when is_binary(camera_id) -> select_mapping_camera(socket, camera_id)
      _ -> socket
    end
  end

  defp select_mapping_camera(socket, camera_id) do
    socket =
      socket
      |> assign(:selected_camera_id, camera_id)
      |> ensure_profiles_loaded(camera_id)

    params =
      socket.assigns.mapping_form.params
      |> Map.put("camera_source_id", camera_id)
      |> maybe_select_first_profile(socket.assigns.profiles_by_camera, camera_id)

    assign(socket, :mapping_form, to_form(params, as: :mapping))
  end

  defp ensure_profiles_loaded(socket, ""), do: socket

  defp ensure_profiles_loaded(socket, camera_id) do
    if Map.has_key?(socket.assigns.profiles_by_camera, camera_id) do
      socket
    else
      profiles = CameraRecordingSettings.list_relay_profiles(socket.assigns.current_scope, camera_id)
      assign(socket, :profiles_by_camera, Map.put(socket.assigns.profiles_by_camera, camera_id, profiles))
    end
  end

  defp maybe_select_first_profile(params, profiles_by_camera, camera_id) do
    profiles = Map.get(profiles_by_camera, camera_id, [])
    current = Map.get(params, "stream_profile_id", "")

    cond do
      profiles == [] ->
        Map.put(params, "stream_profile_id", "")

      Enum.any?(profiles, &(&1.id == current)) ->
        params

      true ->
        Map.put(params, "stream_profile_id", hd(profiles).id)
    end
  end

  defp load_remote_state(socket) do
    cond do
      not VantageClient.enabled?() ->
        socket
        |> assign(:loading?, false)
        |> assign(:available?, false)
        |> assign(
          :error_message,
          "Vantage RPC is not enabled on this deployment (SERVICERADAR_VANTAGE_RPC_ENABLED=true)."
        )

      not VantageClient.stream_metadata_config_available?() ->
        socket
        |> assign(:loading?, false)
        |> assign(:available?, false)
        |> assign(
          :error_message,
          "Connected Vantage service does not advertise the stream_metadata_config capability."
        )

      true ->
        case VantageClient.stream_metadata_config(%{"action" => "get_state"}) do
          {:ok, state} ->
            socket
            |> apply_remote_state(state)
            |> assign(:loading?, false)
            |> assign(:available?, true)
            |> assign(:error_message, nil)

          {:error, reason} ->
            socket
            |> assign(:loading?, false)
            |> assign(:available?, false)
            |> assign(:error_message, "Unable to reach Vantage stream metadata service (#{human_error(reason)}).")
        end
    end
  end

  defp run_config_mutation(socket, payload, success_message) do
    case VantageClient.stream_metadata_config(payload) do
      {:ok, state} ->
        {:noreply,
         socket
         |> apply_remote_state(state)
         |> put_flash(:info, success_message)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Operation failed: #{human_error(reason)}")}
    end
  end

  defp apply_remote_state(socket, state) do
    settings = Map.get(state, "settings") || %{}
    integrations = List.wrap(Map.get(state, "integrations"))
    recent_events = List.wrap(Map.get(state, "recent_events"))
    unmapped = List.wrap(Map.get(state, "unmapped_terminals"))

    mapping_params = socket.assigns.mapping_form.params
    db_integrations = Enum.filter(integrations, &(&1["source"] == "db"))

    mapping_params =
      if Map.get(mapping_params, "integration_id", "") == "" and db_integrations != [] do
        Map.put(mapping_params, "integration_id", hd(db_integrations)["id"])
      else
        mapping_params
      end

    socket
    |> assign(:settings, settings)
    |> assign(:settings_form, build_settings_form(settings))
    |> assign(:integrations, integrations)
    |> assign(:recent_events, recent_events)
    |> assign(:unmapped_terminals, unmapped)
    |> assign(:mapping_form, to_form(mapping_params, as: :mapping))
  end

  defp build_settings_form(settings) when is_map(settings) do
    params = %{
      "tenant_id" => to_string(Map.get(settings, "tenant_id") || ""),
      "publish" => parse_checkbox(Map.get(settings, "publish")),
      "retry_seconds" => to_string(Map.get(settings, "retry_seconds") || 3600)
    }

    to_form(params, as: :settings)
  end

  defp default_integration_form do
    to_form(
      %{
        "id" => "",
        "name" => "",
        "provider" => "shopify_pos",
        "signing_secret" => "",
        "default_time_uncertainty_us" => "1000000",
        "enabled" => true
      },
      as: :integration
    )
  end

  defp default_mapping_form do
    to_form(
      %{
        "integration_id" => "",
        "terminal_ref" => "",
        "camera_source_id" => "",
        "stream_profile_id" => "",
        "conversion_uncertainty_us" => "2000"
      },
      as: :mapping
    )
  end

  defp selected_mapping_profiles(assigns) do
    camera_id = assigns.mapping_form.params["camera_source_id"] || ""
    Map.get(assigns.profiles_by_camera, camera_id, [])
  end

  defp flatten_mappings(integrations) do
    Enum.flat_map(integrations, fn integration ->
      List.wrap(integration["mappings"])
    end)
  end

  defp endpoint_base_url do
    ServiceRadarWebNGWeb.Endpoint.url()
  rescue
    _ -> ""
  end

  defp webhook_url("", id), do: "/api/cameras/metadata/webhooks/#{id}"
  defp webhook_url(base, id), do: "#{String.trim_trailing(base, "/")}/api/cameras/metadata/webhooks/#{id}"

  defp provider_label("shopify_pos"), do: "Shopify POS (HMAC-SHA256)"
  defp provider_label("generic_v1"), do: "Generic Webhook v1 (Bearer)"
  defp provider_label(other), do: to_string(other)

  defp profile_option_label(profile) do
    name = Map.get(profile, :profile_name) || Map.get(profile, :id)
    codec = Map.get(profile, :codec_hint)
    if is_binary(codec) and codec != "", do: "#{name} (#{codec})", else: to_string(name)
  end

  defp format_uncertainty(us) when is_integer(us) and us >= 1_000 do
    "#{Float.round(us / 1_000, 1)} ms"
  end

  defp format_uncertainty(us) when is_integer(us), do: "#{us} us"
  defp format_uncertainty(_), do: "—"

  defp status_label("linked", _reason), do: "Linked"
  defp status_label("pending", _reason), do: "Pending"
  defp status_label("unlinked", reason) when is_binary(reason) and reason != "", do: "Unlinked (#{reason})"
  defp status_label("unlinked", _reason), do: "Unlinked"
  defp status_label(other, _reason), do: to_string(other)

  defp status_badge_class("linked"),
    do: "inline-flex rounded-full bg-emerald-500/15 px-2 py-0.5 font-medium text-emerald-400"

  defp status_badge_class("pending"),
    do: "inline-flex rounded-full bg-amber-500/15 px-2 py-0.5 font-medium text-amber-300"

  defp status_badge_class(_), do: "inline-flex rounded-full bg-rose-500/15 px-2 py-0.5 font-medium text-rose-400"

  defp parse_checkbox(val) when val in [true, "true", "on", "1", 1], do: true
  defp parse_checkbox(_), do: false

  defp parse_int(val, _default) when is_integer(val), do: val

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp parse_int(_, default), do: default

  defp human_error(:signing_secret_required), do: "Shopify webhook signing secret is required"
  defp human_error(:invalid_integration), do: "invalid integration ID, name, or provider"
  defp human_error(:invalid_mapping), do: "invalid terminal reference, camera, or stream profile"
  defp human_error(:invalid_settings), do: "invalid tenant ID or retry window"
  defp human_error(:integration_not_found), do: "integration must be DB-managed before adding mappings"
  defp human_error(:database_unavailable), do: "Vantage database is unavailable"
  defp human_error(:vantage_unavailable), do: "Vantage service did not respond"
  defp human_error(:nats_unavailable), do: "NATS connection is unavailable"
  defp human_error(other), do: to_string(other)
end
