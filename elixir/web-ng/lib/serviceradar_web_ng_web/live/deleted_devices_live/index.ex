defmodule ServiceRadarWebNGWeb.DeletedDevicesLive.Index do
  @moduledoc """
  "Deleted, still seen": devices an operator deleted that a sweep, discovery job, integration,
  camera plugin or agent still finds.

  `/devices/deleted-seen` takes `observer_kind` and `observer_ref` to show what one observer still
  finds, `show=kept` for the devices whose sightings were acknowledged, and `page`.

  Anyone with `devices.view` can read it. Restore and Keep deleted need fleet-wide
  `devices.update`, and Add as new device needs `devices.create`; both are checked on every event.
  An event acts only on a row this page has loaded, and on the reports shown in it.
  """

  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.DeletedDevicesLive.SightingComponents, only: [observer: 1]
  import ServiceRadarWebNGWeb.DeletedDevicesLive.Table, only: [action_help: 1, device_label: 1, device_table: 1]

  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadarWebNG.Devices.DeletedStillSeen
  alias ServiceRadarWebNG.Devices.DeletedStillSeen.Decisions
  alias ServiceRadarWebNG.Devices.DeletedStillSeen.Observers
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceActionRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceResourceData

  require Logger

  @view_denied "You don't have permission to view devices."
  @action_denied "You don't have permission to do that."

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "devices.view") do
      {:ok,
       assign(socket,
         page_title: "Deleted, still seen",
         can_manage: Decisions.can_manage?(scope),
         can_add: Decisions.can_add?(scope),
         filter: %{},
         filter_observer: nil,
         kept: false,
         loaded: false,
         load_error: nil,
         entries: [],
         total: 0,
         page: 1,
         page_size: 1
       )}
    else
      {:ok, socket |> put_flash(:error, @view_denied) |> push_navigate(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      assign(socket, filter: filter(params), kept: params["show"] == "kept", page: page_number(params["page"]))

    if connected?(socket), do: {:noreply, socket |> load() |> name_filter()}, else: {:noreply, socket}
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  def handle_event("page", params, socket) do
    {:noreply, push_patch(socket, to: view_path(socket.assigns, page: page_number(params["page"])))}
  end

  def handle_event("restore", %{"uid" => uid}, socket) do
    act(socket, uid, "devices.update", fn scope, entry ->
      with {:ok, _device} <- Decisions.fetch_deleted(scope, entry.uid),
           :ok <- DeviceResourceData.restore(scope, entry.uid) do
        {:ok, "Restored #{device_label(entry)}."}
      end
    end)
  end

  def handle_event("add_as_new", %{"uid" => uid, "address" => address}, socket) do
    act(socket, uid, "devices.create", fn scope, entry ->
      with {:ok, device} <- Decisions.add_as_new(scope, entry.uid, address, entry.open) do
        {:ok, "Added a new device at #{device.ip}. #{device_label(entry)} stays deleted."}
      end
    end)
  end

  def handle_event("keep", %{"uid" => uid}, socket) do
    act(socket, uid, "devices.update", fn scope, entry ->
      with :ok <- Decisions.keep_deleted(scope, entry.uid, entry.open) do
        {:ok, "#{device_label(entry)} stays deleted."}
      end
    end)
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Authority is read again for every action: a permission revoked after the page was opened
  # refuses it.
  defp act(socket, uid, permission, action) do
    case refresh_authority(socket, permission) do
      {:ok, socket} -> act_on_row(socket, uid, action)
      :error -> {:noreply, socket |> put_flash(:error, @action_denied) |> load()}
    end
  end

  # A second click, or a row someone else has dealt with, finds no such row here or a refusal in
  # the action, and changes nothing.
  defp act_on_row(socket, uid, action) do
    socket = clear_flash(socket)

    case Enum.find(socket.assigns.entries, &(&1.uid == uid)) do
      nil ->
        {:noreply, socket |> put_flash(:info, "That device is no longer in this list.") |> load()}

      entry ->
        {level, message} =
          case action.(socket.assigns.current_scope, entry) do
            {:ok, message} -> {:info, message}
            {:error, reason} -> refusal(reason, device_label(entry))
          end

        {:noreply, socket |> put_flash(level, message) |> load()}
    end
  end

  defp refusal(:not_deleted, label), do: {:info, "#{label} is not a deleted device any more."}
  defp refusal(:already_kept, label), do: {:info, "#{label} is already kept deleted."}

  defp refusal(:changed, label), do: {:error, "Something new was reported for #{label}. Check the row, then try again."}

  defp refusal(:unknown_address, label), do: {:error, "#{label} is no longer seen at that address."}

  defp refusal(:address_in_use, _label),
    do: {:error, "The inventory already has a device at that address, so no device was added."}

  defp refusal(:forbidden, _label), do: {:error, @action_denied}
  defp refusal(%Ash.Error.Forbidden{}, label), do: refusal(:forbidden, label)

  defp refusal(%Ash.Error.Invalid{} = error, label),
    do: {:error, "#{label} was not changed: #{DeviceActionRuntime.format_ash_error(error)}"}

  defp refusal(reason, label) do
    Logger.warning("Deleted device action failed: #{inspect(reason, limit: 5)}")
    {:error, "#{label} was not changed because the request failed. Try again."}
  end

  defp refresh_authority(socket, permission) do
    case RBAC.authorize_current(socket.assigns.current_scope, [permission]) do
      {:ok, scope} ->
        {:ok,
         assign(socket,
           current_scope: scope,
           can_manage: Decisions.can_manage?(scope),
           can_add: Decisions.can_add?(scope)
         )}

      {:error, _reason} ->
        :error
    end
  end

  defp load(socket) do
    case refresh_authority(socket, "devices.view") do
      {:ok, socket} -> load_page(socket)
      :error -> socket |> put_flash(:error, @view_denied) |> push_navigate(to: ~p"/dashboard")
    end
  end

  defp load_page(socket) do
    %{current_scope: scope, filter: filter, kept: kept, page: page} = socket.assigns

    case DeletedStillSeen.page(scope, filter, kept?: kept, page: page) do
      {:ok, result} ->
        socket |> assign(result) |> assign(loaded: true, load_error: nil)

      {:error, reason} ->
        message = if reason == :forbidden, do: @view_denied, else: "Deleted devices could not be loaded."
        assign(socket, loaded: true, load_error: message, entries: [], total: 0)
    end
  end

  defp name_filter(%{assigns: %{filter: %{observer_kind: kind, observer_ref: ref}}} = socket) do
    key = {String.to_existing_atom(kind), ref}
    observers = Observers.resolve(socket.assigns.current_scope, [key])
    assign(socket, :filter_observer, %{kind: elem(key, 0), observer: observers[key]})
  end

  defp name_filter(socket), do: assign(socket, :filter_observer, nil)

  # A reference means nothing without its kind, so both are needed.
  defp filter(%{"observer_kind" => kind, "observer_ref" => ref}) when is_binary(kind) and is_binary(ref) and ref != "" do
    known? = kind in Enum.map(DeletedDeviceSighting.observer_kinds(), &Atom.to_string/1)
    if known? and not String.contains?(ref, <<0>>), do: %{observer_kind: kind, observer_ref: ref}, else: %{}
  end

  defp filter(_params), do: %{}

  defp page_number(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 0 -> page
      _ -> 1
    end
  end

  defp page_number(_value), do: 1

  defp view_path(assigns, changes) do
    kept = Keyword.get(changes, :kept, assigns.kept)
    page = Keyword.get(changes, :page, 1)
    filter = Keyword.get(changes, :filter, assigns.filter)

    params =
      filter
      |> Map.to_list()
      |> Kernel.++(if kept, do: [show: "kept"], else: [])
      |> Kernel.++(if page > 1, do: [page: page], else: [])

    ~p"/devices/deleted-seen?#{params}"
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :timezone, timezone(assigns.current_scope))

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path="/devices/deleted-seen"
      page_title={@page_title}
      shell={:operations}
    >
      <div id="deleted-seen" class="mx-auto w-full max-w-7xl space-y-5 p-6">
        <header class="flex flex-wrap items-start justify-between gap-4">
          <div class="space-y-1">
            <h1 class="text-2xl font-semibold text-sr-ink">Deleted, still seen</h1>
            <p class="text-sm text-sr-muted">Deleted devices that something still finds.</p>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <.ui_button id="deleted-seen-refresh" phx-click="refresh" size="sm" variant="neutral">
              <.icon name="hero-arrow-path" class="size-4" /> Refresh
            </.ui_button>
            <.ui_button navigate={~p"/devices"} size="sm" variant="ghost">Back to devices</.ui_button>
          </div>
        </header>

        <nav class="flex flex-wrap items-center gap-2" aria-label="Which devices to show">
          <.ui_button
            id="deleted-seen-show-open"
            patch={view_path(assigns, kept: false)}
            size="xs"
            variant={if(@kept, do: "ghost", else: "primary")}
            aria-current={if(@kept, do: nil, else: "page")}
          >
            Still seen
          </.ui_button>
          <.ui_button
            id="deleted-seen-show-kept"
            patch={view_path(assigns, kept: true)}
            size="xs"
            variant={if(@kept, do: "primary", else: "ghost")}
            aria-current={if(@kept, do: "page", else: nil)}
          >
            Kept deleted
          </.ui_button>
          <span
            :if={@filter_observer}
            id="deleted-seen-filter"
            class="flex flex-wrap items-center gap-1.5 text-xs"
          >
            Seen by
            <.observer
              kind={@filter_observer.kind}
              observer={@filter_observer.observer}
              current_scope={@current_scope}
            />
            <.ui_button
              id="deleted-seen-clear-filter"
              patch={view_path(assigns, filter: %{})}
              size="xs"
              variant="ghost"
            >
              Show all
            </.ui_button>
          </span>
        </nav>

        <div :if={@load_error} role="alert" class={ui_alert_class("error")}>
          <.icon name="hero-exclamation-circle" class="size-5" />
          <span>{@load_error}</span>
        </div>

        <div :if={not @loaded} role="status" class="flex items-center gap-2 p-4 text-sm text-sr-muted">
          <.ui_spinner size="sm" /> Loading deleted devices...
        </div>

        <div
          :if={@loaded and @entries == [] and is_nil(@load_error)}
          id="deleted-seen-empty"
          role="status"
          class="rounded-sr-surface border border-dashed border-sr-line p-8 text-center text-sm text-sr-muted"
        >
          {if @kept,
            do: "No devices have been kept deleted.",
            else: "No deleted devices are still seen."}
        </div>

        <%= if @entries != [] do %>
          <.action_help can_manage={@can_manage} can_add={@can_add} kept={@kept} />
          <.device_table
            entries={@entries}
            can_manage={@can_manage}
            can_add={@can_add}
            current_scope={@current_scope}
            timezone={@timezone}
          />
          <.ui_pagination
            event="page"
            current_page={@page}
            limit={@page_size}
            total_count={@total}
            result_count={length(@entries)}
            prev_cursor={if(@page > 1, do: "prev")}
            next_cursor={if(@page * @page_size < @total, do: "next")}
          />
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp timezone(%{user: %{timezone: timezone}}) when is_binary(timezone), do: timezone
  defp timezone(_scope), do: "Etc/UTC"
end
