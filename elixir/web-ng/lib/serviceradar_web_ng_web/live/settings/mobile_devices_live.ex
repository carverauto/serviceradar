defmodule ServiceRadarWebNGWeb.Settings.MobileDevicesLive do
  @moduledoc """
  Settings → Mobile Devices. Lists the phones and tablets signed in to the
  ServiceRadar app, and signs them out.

  Every user sees their own. Users with `settings.auth.manage` can switch to
  everyone's.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.OAuth.MobileDevices
  alias ServiceRadarWebNGWeb.Settings.Shell

  @path "/settings/mobile-devices"
  @manage_permission "settings.auth.manage"
  @max_page 10_000

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Mobile Devices")
     |> assign(:current_path, @path)
     |> assign(:state, :loading)
     |> assign(:more?, false)
     |> stream(:devices, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    view = if params["view"] == "all", do: :all, else: :mine
    page = page(params["page"])

    {:noreply, if(connected?(socket), do: load(socket, view, page), else: assign_view(socket, view, page))}
  end

  @impl true
  def handle_event("revoke", %{"id" => id}, socket) do
    # The page can stay open for days, so use the user's rights as they are now.
    with {:ok, scope} <- RBAC.authorize_current(socket.assigns.current_scope, []),
         :ok <- MobileDevices.revoke(scope, id, "/settings/mobile-devices") do
      {:noreply,
       socket |> put_flash(:info, "The device was signed out.") |> load(socket.assigns.view, socket.assigns.page)}
    else
      {:error, :temporarily_unavailable} ->
        {:noreply, put_flash(socket, :error, "The device could not be signed out. Try again.")}

      {:error, _not_found_or_not_allowed} ->
        {:noreply, put_flash(socket, :error, "Device not found.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      page_title={@page_title}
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
        <div class="mx-auto w-full max-w-5xl p-6 space-y-6">
          <header>
            <h1 class="text-2xl font-semibold text-sr-ink">Mobile Devices</h1>
            <p class="text-sm text-sr-muted">
              Phones and tablets signed in to the ServiceRadar app. Revoke a lost device
              to sign it out at once. Other devices stay signed in.
            </p>
          </header>

          <.ui_tabs
            :if={@can_manage?}
            tabs={[
              %{label: "My devices", patch: device_path(:mine, 1), active: @view == :mine},
              %{label: "All users", patch: device_path(:all, 1), active: @view == :all}
            ]}
          />

          <div :if={@state == :loading} class="flex justify-center py-12">
            <.ui_spinner size="lg" />
          </div>

          <div :if={@state == :failed} class={ui_alert_class("error")}>
            <span>The devices could not be loaded. Reload the page to try again.</span>
          </div>

          <div :if={@state == :empty} id="mobile-devices-empty" class={ui_alert_class("info")}>
            <span>No devices to show. Sign in from the ServiceRadar app to add one.</span>
          </div>

          <div :if={@state == :loaded} class="sr-ui-table-shell">
            <table class={ui_table_class(zebra: true)}>
              <thead>
                <tr>
                  <th>Device</th>
                  <th :if={@view == :all}>User</th>
                  <th>Signed in</th>
                  <th>Last used</th>
                  <th>Sign-in method</th>
                  <th>Status</th>
                  <th class="text-right">Actions</th>
                </tr>
              </thead>
              <tbody id="mobile-devices" phx-update="stream">
                <tr :for={{dom_id, device} <- @streams.devices} id={dom_id}>
                  <td class="text-sm font-medium break-words">{device.name || "Unnamed device"}</td>
                  <td :if={@view == :all} class="text-sm">{device.user_email || "Unknown"}</td>
                  <td class="text-sm">
                    <.user_time
                      id={"#{dom_id}-signed-in"}
                      value={device.signed_in_at}
                      timezone={@current_scope.user.timezone || "Etc/UTC"}
                      style={:compact}
                    />
                  </td>
                  <td class="text-sm">
                    <.user_time
                      id={"#{dom_id}-last-used"}
                      value={device.last_used_at}
                      timezone={@current_scope.user.timezone || "Etc/UTC"}
                      style={:compact}
                      fallback="Never"
                    />
                  </td>
                  <td class="text-sm">{auth_method(device.auth_method)}</td>
                  <td>
                    <.ui_badge size="sm" variant={status_variant(device.status)}>
                      {status_label(device.status)}
                    </.ui_badge>
                  </td>
                  <td class="text-right">
                    <.ui_button
                      :if={device.status != :revoked}
                      type="button"
                      phx-click="revoke"
                      phx-value-id={device.id}
                      data-confirm="Sign this device out? Its user must sign in again to use the app."
                      size="sm"
                      variant="ghost"
                      class="text-error"
                    >
                      Revoke
                    </.ui_button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>

          <nav
            :if={@page > 1 or @more?}
            class="flex items-center justify-end gap-2"
            aria-label="Pages"
          >
            <.ui_button
              :if={@page > 1}
              patch={device_path(@view, @page - 1)}
              size="sm"
              variant="outline"
            >
              Previous
            </.ui_button>
            <.ui_button :if={@more?} patch={device_path(@view, @page + 1)} size="sm" variant="outline">
              Next
            </.ui_button>
          </nav>
        </div>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  # Reads the user's rights again before every load, as the revoke event does.
  defp load(socket, view, page) do
    case RBAC.authorize_current(socket.assigns.current_scope, []) do
      {:ok, scope} -> socket |> assign(:current_scope, scope) |> assign_view(view, page) |> list_devices()
      {:error, _reason} -> socket |> assign(can_manage?: false, view: :mine, page: 1) |> assign_failed()
    end
  end

  # Without the permission, the all-users view becomes the user's own devices.
  defp assign_view(socket, view, page) do
    can_manage? = RBAC.can?(socket.assigns.current_scope, @manage_permission)
    {view, page} = if view == :all and not can_manage?, do: {:mine, 1}, else: {view, page}

    assign(socket, can_manage?: can_manage?, view: view, page: page)
  end

  defp list_devices(socket) do
    case MobileDevices.list(socket.assigns.current_scope, socket.assigns.view, socket.assigns.page) do
      {:ok, %{devices: devices, more?: more?}} ->
        socket
        |> assign(:state, if(devices == [], do: :empty, else: :loaded))
        |> assign(:more?, more?)
        |> stream(:devices, devices, reset: true)

      {:error, _reason} ->
        assign_failed(socket)
    end
  end

  defp assign_failed(socket) do
    socket
    |> assign(:state, :failed)
    |> assign(:more?, false)
    |> stream(:devices, [], reset: true)
  end

  defp page(param) when is_binary(param) do
    case Integer.parse(param) do
      {page, ""} when page in 1..@max_page -> page
      _ -> 1
    end
  end

  defp page(_param), do: 1

  defp device_path(:all, page), do: ~p"/settings/mobile-devices?#{[view: "all", page: page]}"
  defp device_path(:mine, page), do: ~p"/settings/mobile-devices?#{[page: page]}"

  defp auth_method(:oidc), do: "Single sign-on"
  defp auth_method(:password), do: "Password"

  defp status_label(:active), do: "Active"
  defp status_label(:expired), do: "Expired"
  defp status_label(:revoked), do: "Revoked"

  defp status_variant(:active), do: "success"
  defp status_variant(:expired), do: "warning"
  defp status_variant(:revoked), do: "ghost"
end
