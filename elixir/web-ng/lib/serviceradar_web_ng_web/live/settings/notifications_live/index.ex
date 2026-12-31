defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index do
  @moduledoc """
  `/settings/notifications` - the operator surface of the notification platform.

  Five tabs, one LiveView, one catalog entry: Channels, Routes and Escalation,
  Silences, Providers, and Delivery Log. The active tab is a nested path segment
  (`/settings/notifications/deliveries`) driven through `handle_params/3` and
  `push_patch/2`, so a tab is deep-linkable, survives a reload, and is shareable;
  the Delivery Log's filters ride in the query string for the same reason - "here
  is why you were not paged" should be a link.

  ## Authorization

  Every `handle_event/3` goes through one gate. The `handle_event/3` clause below
  authorizes the event name against the socket scope with
  `ServiceRadarWebNGWeb.Settings.NotificationsLive.Access` and only then
  dispatches to a handler. Nothing reaches a side effect first. That is stronger
  than a check at the top of each clause, which is only as good as the next
  person's memory, and it is why a forged `save_channel` from a client that never
  rendered the control changes nothing.

  The scope comes from the authenticated session on the socket. No handler reads
  a scope, user id, or permission list out of event parameters, and no
  server-derived field - `partition_id`, `created_by_user_id` - is accepted from
  a form: `partition_id` is bound server-side by the resource's own change, and
  the silence creator is taken from `socket.assigns.current_scope`.

  ## Lifecycle

  The disconnected mount issues no query. It assigns a loading state and empty
  streams; the data loads on the connected `handle_params/3`. Every list is a
  LiveView stream with a server-side bound, and the Delivery Log - the one
  genuinely unbounded table - is bounded to
  `ServiceRadarWebNGWeb.Settings.NotificationsLive.Data.delivery_limit/0` rows per
  window rather than being paged into assigns.

  PubSub is subscribed only when `connected?/1` is true and only for a viewer who
  may read deliveries, and `handle_info/2` re-checks that permission before it
  touches the stream, so a permission revoked mid-session cannot keep pushing
  rows at a socket that may no longer read them.

  ## Nothing here re-decides anything

  Routing, suppression, escalation, retry, failover, and rendering belong to
  `ServiceRadar.Notifications`. This module reads, previews with the engine's own
  `Router` and `MatchExpression.Evaluator`, writes through the Ash actions, and
  renders. The one piece of behaviour it adds is the edge-route safety warning,
  which is a statement about configuration rather than a dispatch decision.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Data
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.DeliveryFilters
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.EditorEvents
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Loading
  alias ServiceRadarWebNGWeb.Settings.Shell

  @deliveries_topic "notifications:deliveries"

  @doc "In-page tab path segments handled by this LiveView (`/settings/notifications/<tab>`)."
  @spec supported_tabs() :: [String.t()]
  def supported_tabs, do: Enum.map(Access.tabs(), & &1.id)

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    case mount_scope(socket, scope) do
      {:ok, current_scope} ->
        {:ok, initial_assigns(socket, current_scope)}

      {:error, :permission_revoked} ->
        {:ok,
         socket
         |> put_flash(:error, "Not authorized to view notification settings")
         |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  # The disconnected render must stay query-free. The connected mount may and
  # must refresh authority before it subscribes to delivery PubSub.
  defp mount_scope(socket, scope) do
    if connected?(socket) do
      Access.authorize_current_access(scope)
    else
      if Access.any_access?(scope),
        do: {:ok, scope},
        else: {:error, :permission_revoked}
    end
  end

  defp initial_assigns(socket, scope) do
    if connected?(socket) and RBAC.can?(scope, Access.deliveries_view()) do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, @deliveries_topic)
    end

    socket
    |> assign(:page_title, "Notifications")
    |> assign(:current_path, "/settings/notifications")
    |> assign(:tab, nil)
    |> assign(:loading, true)
    |> assign_authority(scope)
    |> assign(:channel_index, %{})
    |> assign(:providers, [])
    |> assign(:policies, [])
    |> assign(:schedules, [])
    |> assign(:policy_warnings, %{})
    |> assign(:suppression, nil)
    |> assign(:silence_counts, %{})
    |> assign(:filters, DeliveryFilters.empty())
    |> assign(:channel_form, nil)
    |> assign(:provider_upload, nil)
    |> assign(:provider_versions, nil)
    |> assign(:route_form, nil)
    |> assign(:policy_form, nil)
    |> assign(:silence_form, nil)
    |> assign(:test_result, nil)
    |> assign(:preview, nil)
    |> assign(:selected_delivery, nil)
    |> assign(:confirmation, nil)
    |> stream(:channels, [])
    |> stream(:routes, [])
    |> stream(:silences, [])
    |> stream(:providers, [])
    |> stream(:deliveries, [])
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case refresh_scope_for_params(socket) do
      {:ok, socket} ->
        handle_authorized_params(params, socket)

      {:error, :permission_revoked} ->
        {:noreply,
         socket
         |> put_flash(:error, "Not authorized to view notification settings")
         |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  defp handle_authorized_params(params, socket) do
    scope = socket.assigns.current_scope

    case resolve_tab(scope, params["tab"]) do
      {:ok, tab} ->
        {:noreply, socket |> assign_tab(tab, params) |> Loading.load_tab(tab)}

      {:fallback, tab, message} ->
        # The requested tab is not this scope's to see - or does not exist - so
        # the permitted tab is rendered instead and the URL is corrected. The
        # forbidden tab's data is never loaded, so nothing about it reaches the
        # client even for the instant before the patch lands.
        socket =
          socket
          |> maybe_flash(message)
          |> assign_tab(tab, params)
          |> Loading.load_tab(tab)

        {:noreply, patch_to_tab(socket, tab)}

      :none ->
        {:noreply,
         socket
         |> put_flash(:error, "Not authorized to view notification settings")
         |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  # The disconnected mount deliberately performs no database work. Once the
  # socket is connected, refresh authority before any tab query is issued.
  defp refresh_scope_for_params(socket) do
    if connected?(socket) do
      case Access.authorize_current_access(socket.assigns.current_scope) do
        {:ok, current_scope} -> {:ok, assign_authority(socket, current_scope)}
        _denied -> {:error, :permission_revoked}
      end
    else
      {:ok, socket}
    end
  end

  defp assign_authority(socket, scope) do
    socket
    |> assign(:current_scope, scope)
    |> assign(:visible_tabs, Access.visible_tabs(scope))
    |> assign(:can_manage_channels, RBAC.can?(scope, Access.channels_manage()))
    |> assign(:can_test_send, RBAC.can?(scope, Access.test_send()))
    |> assign(:can_manage_routes, RBAC.can?(scope, Access.routes_manage()))
    |> assign(:can_manage_silences, RBAC.can?(scope, Access.silences_manage()))
    |> assign(:can_manage_providers, RBAC.can?(scope, Access.providers_manage()))
  end

  defp assign_tab(socket, tab, params) do
    socket
    |> assign(:tab, tab)
    |> assign(:current_path, "/settings/notifications/#{tab.id}")
    |> assign(:filters, DeliveryFilters.parse(params))
  end

  # Patch only over a live socket. A disconnected render has no navigation to
  # annotate; it simply renders the permitted tab, and the URL is corrected the
  # moment the socket connects.
  defp patch_to_tab(socket, tab) do
    if connected?(socket) do
      push_patch(socket, to: ~p"/settings/notifications/#{tab.id}")
    else
      socket
    end
  end

  # A tab segment is operator-supplied text. It is resolved through the
  # whitelist, never cast into an atom, and a tab the scope may not see falls
  # back to a permitted one rather than rendering a half-populated page.
  defp resolve_tab(scope, nil) do
    # No segment: land on the first permitted tab and correct the URL so it
    # names the tab it is showing. No flash - nothing went wrong.
    case Access.default_tab(scope) do
      nil -> :none
      tab -> {:fallback, tab, nil}
    end
  end

  defp resolve_tab(scope, requested) do
    with {:ok, tab} <- Access.tab(requested),
         true <- Access.visible_tab?(scope, tab) do
      {:ok, tab}
    else
      :error -> fallback(scope, "That notification tab does not exist.")
      false -> fallback(scope, "You do not have access to that notification tab.")
    end
  end

  defp maybe_flash(socket, nil), do: socket
  defp maybe_flash(socket, message), do: put_flash(socket, :error, message)

  defp fallback(scope, message) do
    case Access.default_tab(scope) do
      nil -> :none
      tab -> {:fallback, tab, message}
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    case Access.authorize_event(socket.assigns.current_scope, event) do
      {:ok, current_scope} ->
        socket
        |> assign_authority(current_scope)
        |> then(&handle_authorized(event, params, &1))

      {:error, :forbidden} ->
        {:noreply, put_flash(socket, :error, "You are not authorized to perform that action.")}

      {:error, :unknown_event} ->
        {:noreply, socket}
    end
  end

  defp handle_authorized("filter_deliveries", params, socket) do
    query = params |> DeliveryFilters.parse() |> DeliveryFilters.to_params()
    {:noreply, push_patch(socket, to: deliveries_path(query))}
  end

  defp handle_authorized("clear_delivery_filters", _params, socket) do
    {:noreply, push_patch(socket, to: deliveries_path(%{}))}
  end

  defp handle_authorized("show_delivery", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Data.fetch_delivery(scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "That delivery is not available.")}

      delivery ->
        {:noreply,
         assign(socket, :selected_delivery, %{
           delivery: delivery,
           chain: Data.failover_chain(scope, delivery)
         })}
    end
  end

  defp handle_authorized("close_delivery", _params, socket) do
    {:noreply, assign(socket, :selected_delivery, nil)}
  end

  defp handle_authorized(event, params, socket), do: EditorEvents.handle_authorized(event, params, socket)

  @impl true
  def handle_info({:notification_delivery, delivery}, socket) do
    # Re-checked here, not only at subscribe: a permission revoked mid-session
    # must stop the feed for this socket, and an envelope for a record the viewer
    # may not read is never rendered.
    case Access.authorize_current(socket.assigns.current_scope, Access.deliveries_view()) do
      {:ok, current_scope} ->
        socket = assign_authority(socket, current_scope)
        on_log? = match?(%{id: "deliveries"}, socket.assigns.tab)

        if on_log? do
          {:noreply, stream_insert(socket, :deliveries, delivery, at: 0)}
        else
          {:noreply, socket}
        end

      _revoked ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :tabs, tab_links(assigns))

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
        <section class="space-y-2">
          <p class="text-sm font-medium text-sr-brand">Settings</p>
          <h1 class="text-2xl font-semibold tracking-normal">Notifications</h1>
          <p class="max-w-3xl text-sm text-sr-ink/65">
            Channels, routing, escalation, silences, providers, and the delivery audit that
            answers "why was I not paged?".
          </p>
        </section>

        <div role="tablist" aria-label="Notification settings sections">
          <.ui_tabs tabs={@tabs} />
        </div>

        <div :if={@tab}>
          <Components.channels_tab
            :if={@tab.id == "channels"}
            streams={@streams}
            can_manage={@can_manage_channels}
            can_test={@can_test_send}
            channel_form={@channel_form}
            providers={@providers}
            channel_index={@channel_index}
            test_result={@test_result}
            loading={@loading}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />

          <Components.routes_tab
            :if={@tab.id == "routes"}
            streams={@streams}
            can_manage={@can_manage_routes}
            route_form={@route_form}
            policy_form={@policy_form}
            policies={@policies}
            schedules={@schedules}
            channel_index={@channel_index}
            policy_warnings={@policy_warnings}
            preview={@preview}
            loading={@loading}
          />

          <Components.silences_tab
            :if={@tab.id == "silences"}
            streams={@streams}
            can_manage={@can_manage_silences}
            silence_form={@silence_form}
            suppression={@suppression}
            silence_counts={@silence_counts}
            loading={@loading}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />

          <Components.providers_tab
            :if={@tab.id == "providers"}
            streams={@streams}
            can_manage={@can_manage_providers}
            upload={@provider_upload}
            versions={@provider_versions}
            loading={@loading}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />

          <Components.deliveries_tab
            :if={@tab.id == "deliveries"}
            streams={@streams}
            filters={@filters}
            channel_index={@channel_index}
            selected={@selected_delivery}
            limit={Data.delivery_limit()}
            loading={@loading}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />
        </div>

        <Components.confirmation_dialog confirmation={@confirmation} />
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp tab_links(assigns) do
    active_id = assigns.tab && assigns.tab.id

    Enum.map(assigns.visible_tabs, fn tab ->
      %{
        label: tab.label,
        patch: ~p"/settings/notifications/#{tab.id}",
        active: tab.id == active_id,
        variant: if(tab.id == active_id, do: "primary", else: "ghost")
      }
    end)
  end

  defp deliveries_path(query) when map_size(query) == 0 do
    ~p"/settings/notifications/deliveries"
  end

  defp deliveries_path(query), do: ~p"/settings/notifications/deliveries?#{query}"
end
