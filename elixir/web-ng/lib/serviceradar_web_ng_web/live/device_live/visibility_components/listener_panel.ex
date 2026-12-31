defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.ListenerPanel do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeviceLive.ProcessTablePagination, only: [search_bar: 1, paginator: 1]

  alias ServiceRadarWebNGWeb.DeviceLive.ProcessTablePagination
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Listeners
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values

  attr(:device_row, :map, required: true)
  attr(:search, :string, default: "")
  attr(:page, :integer, default: 1)
  attr(:timezone, :string, default: "Etc/UTC")

  def process_listeners_tab_content(assigns) do
    snapshot = Listeners.process_listener_snapshot(assigns.device_row)
    rows = Map.get(snapshot, :entries, [])

    pagination =
      ProcessTablePagination.paginate(rows, assigns.search, assigns.page, fields: &process_listener_search_fields/1)

    assigns =
      assigns
      |> assign(:snapshot, snapshot)
      |> assign(:rows, pagination.rows)
      |> assign(:pagination, pagination)
      |> assign(:row_count, pagination.total)
      |> assign(:summary_entry_count, Listeners.process_listener_summary_entry_count(assigns.device_row))
      |> assign(:agent_host, Values.agent_device?(assigns.device_row))

    ~H"""
    <div class="rounded-xl border border-sr-line bg-sr-surface">
      <div class="border-b border-sr-line px-4 py-3">
        <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div class="flex items-center gap-2">
            <.icon name="hero-command-line" class="size-4 text-sr-brand" />
            <span class="text-sm font-semibold">Process Listeners</span>
            <.ui_badge :if={@row_count > 0} size="sm" variant="ghost">
              {@row_count} sockets
            </.ui_badge>
          </div>
          <div
            :if={
              Values.metadata_present?(@snapshot.fingerprint) or
                Values.metadata_present?(@snapshot.observed_at)
            }
            class="flex flex-wrap items-center gap-2 text-xs text-sr-muted"
          >
            <span :if={Values.metadata_present?(@snapshot.fingerprint)} class="font-mono">
              {@snapshot.fingerprint}
            </span>
            <.user_time
              :if={Values.metadata_present?(@snapshot.observed_at)}
              id={"device-process-listeners-#{Values.visibility_device_key(@device_row)}-observed-at"}
              value={@snapshot.observed_at}
              timezone={@timezone}
              style={:compact}
              class="font-mono"
            />
          </div>
        </div>

        <div :if={@row_count > 0} class="mt-3">
          <.search_bar
            id="process-listeners-search"
            event="process_listeners_search"
            search={@search}
            placeholder="Search by process, PID, protocol…"
            total={@pagination.total}
            filtered_total={@pagination.filtered_total}
            filtered?={@pagination.filtered?}
            unit="sockets"
          />
        </div>
      </div>

      <div :if={not @agent_host and @row_count == 0} class="px-4 py-8 text-sm text-sr-muted">
        Process listener snapshots are available on devices linked to a ServiceRadar agent.
      </div>

      <div
        :if={@agent_host and @row_count == 0 and @summary_entry_count > 0}
        class="px-4 py-8 text-sm text-sr-muted"
      >
        A process listener summary ({@summary_entry_count} sockets) was reported, but entry details
        are not yet available.
      </div>

      <div
        :if={@agent_host and @row_count == 0 and @summary_entry_count == 0}
        class="px-4 py-8 text-sm text-sr-muted"
      >
        No local process listener snapshot has been reported for this agent host yet.
      </div>

      <div
        :if={@row_count > 0 and @pagination.filtered_total == 0}
        class="px-4 py-8 text-sm text-sr-muted"
      >
        No process listeners match the current search.
      </div>

      <div :if={@pagination.filtered_total > 0} class="overflow-x-auto">
        <table class={ui_table_class(size: "sm")}>
          <thead>
            <tr>
              <th>Endpoint</th>
              <th>Protocol</th>
              <th>Process</th>
              <th>PID</th>
              <th>UID/GID</th>
              <th>Container</th>
              <th>Command</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows}>
              <td class="font-mono text-xs">{Listeners.process_listener_endpoint(row)}</td>
              <td>
                <.ui_badge size="sm" variant="outline" class="uppercase">
                  {Values.default_display(row.transport_protocol)}
                </.ui_badge>
              </td>
              <td class="font-medium">{Values.default_display(row.comm)}</td>
              <td class="font-mono text-xs">
                {Values.default_display(row.pid)}
                <span :if={row.tgid != nil and row.tgid != row.pid} class="text-sr-muted">
                  / {row.tgid}
                </span>
              </td>
              <td class="font-mono text-xs">{Listeners.process_listener_uid_gid(row)}</td>
              <td class="font-mono text-xs">
                {Listeners.process_listener_container(row.container_id)}
              </td>
              <td class="max-w-xl break-words font-mono text-xs">
                {Listeners.process_listener_cmdline(row.redacted_cmdline)}
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <.paginator
        page={@pagination.page}
        page_count={@pagination.page_count}
        range_start={@pagination.range_start}
        range_end={@pagination.range_end}
        filtered_total={@pagination.filtered_total}
        prev_event="process_listeners_prev_page"
        next_event="process_listeners_next_page"
        unit="sockets"
      />
    </div>
    """
  end

  defp process_listener_search_fields(row) when is_map(row) do
    [
      row.comm,
      row.pid,
      row.tgid,
      row.transport_protocol,
      row.local_ip,
      row.local_port,
      row.container_id,
      Listeners.process_listener_cmdline(row.redacted_cmdline)
    ]
  end

  defp process_listener_search_fields(_row), do: []
end
