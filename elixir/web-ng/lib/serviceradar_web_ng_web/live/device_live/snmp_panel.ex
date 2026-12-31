defmodule ServiceRadarWebNGWeb.DeviceLive.SNMPPanel do
  @moduledoc """
  The device SNMP tab keeps its own pagination and async result so unrelated
  device events do not restart a read or move the user back to page one.
  """
  use ServiceRadarWebNGWeb, :live_component

  alias ServiceRadarWebNG.Devices.SNMPReadings

  @impl true
  def update(assigns, socket) do
    current = socket.assigns
    changed = current[:current_scope] != assigns.current_scope or current[:device_uid] != assigns.device_uid
    socket = assign(socket, assigns)
    {:ok, if(changed, do: load(socket, 1), else: socket)}
  end

  @impl true
  def handle_event("refresh", _, socket), do: {:noreply, load(socket, socket.assigns.page)}

  def handle_event("page", %{"direction" => direction}, socket) do
    page = socket.assigns.page

    case {direction, socket.assigns.readings.result} do
      {"next", %{pagination: %{has_more: true}}} -> {:noreply, load(socket, page + 1)}
      {"previous", _} when page > 1 -> {:noreply, load(socket, page - 1)}
      _ -> {:noreply, socket}
    end
  end

  defp load(socket, page) do
    scope = socket.assigns.current_scope
    uid = socket.assigns.device_uid

    socket
    |> assign(:page, page)
    |> assign_async(
      :readings,
      fn ->
        with {:ok, result} <- SNMPReadings.fetch(scope, uid, %{"page" => page}) do
          {:ok, %{readings: result}}
        end
      end,
      reset: true
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="space-y-4">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 class="font-semibold text-sr-ink">SNMP readings</h2>
          <p class="text-sm text-sr-muted">
            Last reported values. Refresh reads stored samples without polling the device.
          </p>
        </div>
        <div class="flex items-center gap-2">
          <.ui_button
            :if={RBAC.can?(@current_scope, "settings.snmp_profiles.manage")}
            navigate={~p"/settings/snmp"}
            variant="ghost"
          >
            Manage profiles
          </.ui_button>
          <.ui_button
            id="snmp-refresh"
            type="button"
            phx-click="refresh"
            phx-target={@myself}
            disabled={!!@readings.loading}
            variant="outline"
          >
            <.icon name="hero-arrow-path" class="size-4" /> Refresh
          </.ui_button>
        </div>
      </div>
      <.async_result :let={result} assign={@readings}>
        <:loading><.ui_spinner /> Loading SNMP readings</:loading>
        <:failed :let={reason}>
          <p id="snmp-error" role="alert" class="text-sm text-sr-muted">{failure(reason)}</p>
        </:failed>
        <p :if={result.data == []} class="text-sm text-sr-muted" id="snmp-empty">
          {if @page == 1,
            do:
              "No device readings yet. Check the profile, selected OIDs and credential. Port counters appear under Interfaces.",
            else: "No further readings. Return to the previous page."}
        </p>
        <div class="space-y-4">
          <.group
            :for={{group, rows} <- groups(result.data)}
            title={group}
            rows={rows}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />
        </div>
        <div :if={result.data != []} class="text-xs text-sr-muted">
          A reading is stale after two polling intervals. The source profile identifies the
          last observation. An unknown interval means freshness cannot be determined.
          Stored snapshots without scale and delta provenance show raw values without inferred units,
          states or byte totals.
        </div>
        <nav
          :if={@page > 1 or result.pagination.has_more}
          class="flex justify-end gap-2 items-center text-sm"
          aria-label="SNMP pages"
        >
          <.ui_button
            type="button"
            variant="outline"
            phx-click="page"
            phx-value-direction="previous"
            phx-target={@myself}
            disabled={@page == 1}
          >Previous</.ui_button>
          Page {@page}
          <.ui_button
            type="button"
            variant="outline"
            phx-click="page"
            phx-value-direction="next"
            phx-target={@myself}
            disabled={!result.pagination.has_more}
          >Next</.ui_button>
        </nav>
      </.async_result>
    </section>
    """
  end

  defp groups(rows), do: rows |> Enum.group_by(& &1.group) |> Enum.sort_by(&elem(&1, 0))

  defp group(assigns) do
    {scalars, indexed} = Enum.split_with(assigns.rows, &(&1.oid_index == ""))
    assigns = assign(assigns, scalars: scalars, indexed: indexed)

    ~H"""
    <.ui_panel>
      <:header>
        <h3 class="font-semibold">{@title}</h3>
      </:header>
      <dl :if={@scalars != []} class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
        <div
          :for={row <- @scalars}
          class="rounded-sr-control border border-sr-line p-3 space-y-2 min-w-0"
        >
          <dt><.name row={row} /></dt>
          <dd class="text-lg font-semibold"><.value row={row} timezone={@timezone} /></dd>
          <dd><.source row={row} timezone={@timezone} /></dd>
        </div>
      </dl>
      <div :if={@indexed != []} class="overflow-x-auto">
        <table class={ui_table_class(size: "sm")}>
          <caption class="sr-only">Indexed {@title} readings</caption>
          <thead>
            <tr>
              <th>Component</th><th>Reading</th><th>Value</th><th>Last observed</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @indexed} data-index={row.oid_index} data-oid={row.oid}>
              <th scope="row">
                <div :if={row.label} class="font-medium break-all">{row.label}</div>
                <div class="text-xs text-sr-muted font-mono">Index {row.oid_index}</div>
              </th>
              <td><.name row={row} /></td>
              <td><.value row={row} timezone={@timezone} /></td>
              <td><.source row={row} timezone={@timezone} /></td>
            </tr>
          </tbody>
        </table>
      </div>
    </.ui_panel>
    """
  end

  defp name(assigns) do
    ~H"""
    <span class="font-medium break-all">{@row.name}</span>
    <span class="block text-xs text-sr-muted font-mono break-all">{@row.oid}</span>
    """
  end

  defp value(assigns) do
    ~H"""
    <div class="break-all tabular-nums">
      <span :if={@row.state}>{@row.state}</span>
      <span :if={@row.state} class="text-sr-muted text-sm">({@row.value})</span>
      <span :if={!@row.state}>{@row.formatted_value || @row.value || "Unavailable"}</span>
      <span :if={@row.unit && @row.value && !@row.formatted_value} class="text-sm text-sr-muted">
        {@row.unit}
      </span>
      <span :if={@row.booted_at} class="block text-xs font-normal text-sr-muted">
        Booted
        <.user_time
          id={"snmp-booted-#{@row.oid}-#{@row.oid_index}"}
          value={@row.booted_at}
          timezone={@timezone}
          style={:compact}
          fallback=""
        />
      </span>
      <span :if={@row.capacity_bytes} class="block text-sm text-sr-muted">{@row.capacity_bytes} bytes</span>
    </div>
    """
  end

  defp source(assigns) do
    ~H"""
    <div class="space-y-1 text-xs text-sr-muted">
      <div class="flex flex-wrap items-center gap-2">
        <.ui_badge variant={badge(@row.freshness)}>{@row.freshness}</.ui_badge>
        <.user_time
          id={"snmp-observation-#{@row.oid}-#{@row.oid_index}"}
          value={@row.observed_at}
          timezone={@timezone}
          style={:compact}
          fallback=""
        />
        <span :if={@row.age_seconds}>{age(@row.age_seconds)} ago at refresh</span>
      </div>
      <div>
        {@row.profile_name || "Unknown profile"}<span :if={@row.poll_interval_seconds}> · {@row.poll_interval_seconds}s</span>
      </div>
    </div>
    """
  end

  defp age(seconds) when seconds < 60, do: "#{seconds}s"
  defp age(seconds) when seconds < 3600, do: "#{div(seconds, 60)}m"
  defp age(seconds) when seconds < 86_400, do: "#{div(seconds, 3600)}h"
  defp age(seconds), do: "#{div(seconds, 86_400)}d"

  defp badge(:stale), do: "warning"
  defp badge(_), do: "ghost"

  defp failure({:error, :forbidden}), do: "Permission to view SNMP metrics is required."
  defp failure(_), do: "SNMP readings are unavailable. Try refreshing."
end
