defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Deliveries do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.DeliveryFilters
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  def deliveries_tab(assigns) do
    ~H"""
    <div class="space-y-4">
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Delivery Log</div>
            <p class="text-xs text-sr-muted">
              Every attempt, including the ones that never went out. A withheld notification is
              recorded with its suppression reason rather than dropped, which is what makes
              "why was I not paged?" answerable.
            </p>
          </div>
        </:header>

        <form phx-change="filter_deliveries" class="grid grid-cols-1 gap-3 md:grid-cols-4">
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">State</span>
            <select name="state" class={ui_field_class(size: "sm", class: "w-full")}>
              <option value="">All states</option>
              <option
                :for={{label, value} <- Presentation.delivery_state_options()}
                value={value}
                selected={to_string(@filters.state) == value}
              >
                {label}
              </option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Suppression reason</span>
            <select name="suppression_reason" class={ui_field_class(size: "sm", class: "w-full")}>
              <option value="">Any reason</option>
              <option
                :for={{label, value} <- Presentation.suppression_reason_options()}
                value={value}
                selected={to_string(@filters.suppression_reason) == value}
              >
                {label}
              </option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Channel</span>
            <select name="channel_id" class={ui_field_class(size: "sm", class: "w-full")}>
              <option value="">Any channel</option>
              <option
                :for={{id, channel} <- Enum.sort_by(@channel_index, fn {_id, c} -> c.name end)}
                value={id}
                selected={@filters.channel_id == id}
              >
                {channel.name}
              </option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Alert id</span>
            <input
              type="text"
              name="alert_id"
              value={@filters.alert_id}
              phx-debounce="400"
              placeholder="uuid"
              class={ui_field_class(size: "sm", class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Execution route</span>
            <select name="execution_route" class={ui_field_class(size: "sm", class: "w-full")}>
              <option value="">Any route</option>
              <option value="control_plane" selected={@filters.execution_route == :control_plane}>
                Control plane
              </option>
              <option value="edge_agent" selected={@filters.execution_route == :edge_agent}>
                Edge agent
              </option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Payload format</span>
            <select name="payload_format" class={ui_field_class(size: "sm", class: "w-full")}>
              <option value="">Any format</option>
              <option
                :for={{label, value} <- Presentation.payload_format_options()}
                value={value}
                selected={to_string(@filters.payload_format) == value}
              >
                {label}
              </option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Provider version</span>
            <input
              type="number"
              min="1"
              name="provider_version"
              value={@filters.provider_version}
              phx-debounce="400"
              class={ui_field_class(size: "sm", class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Test sends</span>
            <select name="is_test" class={ui_field_class(size: "sm", class: "w-full")}>
              <option value="" selected={is_nil(@filters.is_test)}>Include</option>
              <option value="false" selected={@filters.is_test == false}>Exclude</option>
              <option value="true" selected={@filters.is_test == true}>Only tests</option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-xs font-medium text-sr-ink">Window</span>
            <select name="window" class={ui_field_class(size: "sm", class: "w-full")}>
              <option
                :for={{label, value} <- DeliveryFilters.window_options()}
                value={value}
                selected={@filters.window == value}
              >
                {label}
              </option>
            </select>
          </label>
          <div class="flex items-end">
            <.ui_button type="button" size="sm" variant="ghost" phx-click="clear_delivery_filters">
              Clear filters
            </.ui_button>
          </div>
        </form>

        <Shared.loading_skeleton loading={@loading} />

        <div :if={not @loading} class="mt-3 overflow-x-auto">
          <table class={ui_table_class(size: "sm", class: "w-full")}>
            <thead>
              <tr>
                <th scope="col">State</th>
                <th scope="col">Alert</th>
                <th scope="col">Channel / step</th>
                <th scope="col">Attempts</th>
                <th scope="col">Dispatch</th>
                <th scope="col">Timing</th>
                <th scope="col" class="text-right">Detail</th>
              </tr>
            </thead>
            <tbody id="notification-deliveries" phx-update="stream">
              <tr :for={{dom_id, delivery} <- @streams.deliveries} id={dom_id}>
                <td>
                  <Shared.state_badge
                    label={Presentation.delivery_state_label(delivery.state)}
                    variant={Presentation.delivery_state_variant(delivery.state)}
                  />
                  <div :if={delivery.suppression_reason} class="mt-1" data-suppression-reason>
                    <Shared.state_badge
                      label={Presentation.suppression_reason_label(delivery.suppression_reason)}
                      variant="warning"
                    />
                    <div class="mt-1 text-[11px] leading-tight text-sr-muted">
                      {Presentation.suppression_reason_explanation(delivery.suppression_reason)}
                    </div>
                    <div :if={delivery.occurrence_count > 1} class="text-[11px] text-sr-muted">
                      recorded {delivery.occurrence_count} times, last
                      <.user_time
                        id={"notification-delivery-#{delivery.id}-last-evaluated-at"}
                        value={delivery.last_evaluated_at}
                        timezone={@timezone}
                        style={:full}
                        fallback="-"
                      />
                    </div>
                  </div>
                  <Shared.state_badge :if={delivery.is_test} label="Test send" variant="info" />
                </td>
                <td class="text-xs">
                  <.delivery_alert delivery={delivery} lookup={&MibCatalogLoader.lookup_oid/1} />
                </td>
                <td class="text-xs">
                  <div>{Shared.channel_label(delivery.channel_id, @channel_index)}</div>
                  <div :if={delivery.step_number} class="text-sr-muted">
                    step {delivery.step_number}
                  </div>
                  <div :if={delivery.dedupe_key} class="font-mono text-[11px] text-sr-muted">
                    {Presentation.truncate(delivery.dedupe_key, 40)}
                  </div>
                </td>
                <td class="text-xs">
                  <div>{delivery.attempt_count} of {delivery.max_attempts}</div>
                  <div :if={delivery.next_attempt_at} class="text-sr-muted">
                    next
                    <.user_time
                      id={"notification-delivery-#{delivery.id}-next-attempt-at"}
                      value={delivery.next_attempt_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                  <div :if={delivery.error_class} class="text-error">{delivery.error_class}</div>
                  <div :if={delivery.error_message} class="max-w-xs break-words text-sr-muted">
                    {Presentation.truncate(delivery.error_message, 140)}
                  </div>
                </td>
                <td class="text-xs text-sr-muted">
                  <div>{Presentation.execution_route_label(delivery.execution_route)}</div>
                  <div :if={delivery.agent_uid}>agent {delivery.agent_uid}</div>
                  <div :if={delivery.payload_format}>
                    format {delivery.payload_format}
                  </div>
                  <div :if={delivery.provider_version}>
                    provider v{delivery.provider_version}
                  </div>
                  <div :if={delivery.originating_delivery_id} data-failover>
                    <Shared.state_badge label="Failover" variant="warning" />
                  </div>
                </td>
                <td class="text-xs text-sr-muted">
                  <div>
                    queued
                    <.user_time
                      id={"notification-delivery-#{delivery.id}-queued-at"}
                      value={delivery.queued_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                  <div>
                    started
                    <.user_time
                      id={"notification-delivery-#{delivery.id}-started-at"}
                      value={delivery.started_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                  <div>
                    finished
                    <.user_time
                      id={"notification-delivery-#{delivery.id}-finished-at"}
                      value={delivery.finished_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                </td>
                <td class="text-right">
                  <.ui_button
                    size="xs"
                    variant="ghost"
                    phx-click="show_delivery"
                    phx-value-id={delivery.id}
                  >
                    Open
                  </.ui_button>
                </td>
              </tr>
            </tbody>
          </table>
          <p class="mt-2 text-xs text-sr-muted">
            Showing at most {@limit} rows for the selected window. Narrow the filters to move the
            window rather than loading the whole table.
          </p>
        </div>
      </.ui_panel>

      <.delivery_detail
        selected={@selected}
        channel_index={@channel_index}
        timezone={@timezone}
      />
    </div>
    """
  end

  attr :selected, :map, default: nil
  attr :channel_index, :map, default: %{}
  attr :timezone, :string, default: "Etc/UTC"

  def delivery_detail(assigns) do
    ~H"""
    <.ui_modal
      :if={@selected}
      id="notification-delivery-detail"
      size="lg"
      on_cancel={JS.push("close_delivery")}
    >
      <:title>Delivery detail</:title>

      <div class="space-y-3 text-sm">
        <div class="flex flex-wrap gap-2">
          <Shared.state_badge
            label={Presentation.delivery_state_label(@selected.delivery.state)}
            variant={Presentation.delivery_state_variant(@selected.delivery.state)}
          />
          <Shared.state_badge
            :if={@selected.delivery.suppression_reason}
            label={Presentation.suppression_reason_label(@selected.delivery.suppression_reason)}
            variant="warning"
          />
          <Shared.state_badge :if={@selected.delivery.is_test} label="Test send" variant="info" />
        </div>

        <dl class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs">
          <div class="contents">
            <dt class="text-sr-muted">Channel</dt>
            <dd>{Shared.channel_label(@selected.delivery.channel_id, @channel_index)}</dd>
          </div>
          <div class="contents">
            <dt class="text-sr-muted">Correlation id</dt>
            <dd class="break-all font-mono">
              {@selected.delivery.external_correlation_id || "-"}
            </dd>
          </div>
          <div class="contents">
            <dt class="text-sr-muted">Command id</dt>
            <dd class="break-all font-mono">{@selected.delivery.command_id || "-"}</dd>
          </div>
          <div class="contents">
            <dt class="text-sr-muted">Payload digest</dt>
            <dd class="break-all font-mono">
              {@selected.delivery.rendered_payload_digest || "-"}
            </dd>
          </div>
        </dl>

        <div>
          <div class="text-sm font-semibold">Redacted payload summary</div>
          <p class="text-xs text-sr-muted">
            The wire payload is never displayed. This is the redacted summary the engine persisted,
            alongside the digest that identifies the body that actually went out.
          </p>
          <dl class="mt-1 grid grid-cols-2 gap-x-4 text-xs">
            <div
              :for={{key, value} <- Presentation.payload_summary(@selected.delivery.result_summary)}
              class="contents"
            >
              <dt class="text-sr-muted">{key}</dt>
              <dd class="break-words">{value}</dd>
            </div>
          </dl>
          <Shared.contract_view
            id={"delivery-#{@selected.delivery.id}-contract"}
            view={
              Contracts.delivery_view(
                @selected.delivery.result_summary,
                delivery_provider(@selected, @channel_index)
              )
            }
            class="mt-3"
            only_contract={true}
            timezone={@timezone}
          />
        </div>

        <div :if={Presentation.suppressing_silence_id(@selected.delivery.result_summary)}>
          <div class="text-sm font-semibold">Why this was withheld</div>
          <p class="text-xs">
            {Presentation.suppression_reason_explanation(@selected.delivery.suppression_reason)}
            <.link patch={~p"/settings/notifications/silences"} class="text-sr-brand hover:underline">
              Open the silence
            </.link>
            <span class="font-mono">
              ({Presentation.suppressing_silence_id(@selected.delivery.result_summary)})
            </span>
          </p>
        </div>

        <div :if={@selected.chain.origin || @selected.chain.successors != []}>
          <div class="text-sm font-semibold">Failover chain</div>
          <p :if={@selected.chain.origin} class="text-xs">
            This row is a failover from
            <.link
              patch={
                ~p"/settings/notifications/deliveries?#{%{"alert_id" => @selected.chain.origin.alert_id}}"
              }
              class="text-sr-brand hover:underline"
            >
              the attempt on {Shared.channel_label(@selected.chain.origin.channel_id, @channel_index)}
            </.link>
            ({Presentation.delivery_state_label(@selected.chain.origin.state)}). It is not an
            independent dispatch.
          </p>
          <ul :if={@selected.chain.successors != []} class="mt-1 list-disc pl-5 text-xs">
            <li :for={successor <- @selected.chain.successors}>
              failed over to {Shared.channel_label(successor.channel_id, @channel_index)} - {Presentation.delivery_state_label(
                successor.state
              )}
            </li>
          </ul>
        </div>
      </div>

      <:actions>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="close_delivery">Close</.ui_button>
      </:actions>
    </.ui_modal>
    """
  end

  defp delivery_provider(%{delivery: %{channel_id: channel_id}}, channel_index) when not is_nil(channel_id) do
    channel_index
    |> Map.get(to_string(channel_id))
    |> Shared.channel_provider()
  end

  defp delivery_provider(_selected, _channel_index), do: nil

  attr :delivery, :map, required: true
  attr :lookup, :any, required: true

  def delivery_alert(assigns) do
    title = Presentation.alert_title(snapshot_title(assigns.delivery), assigns.lookup)
    assigns = assign(assigns, :alert, title)

    ~H"""
    <div class="font-medium text-sr-ink" title={@alert.stored_title}>
      {Presentation.truncate(@alert.title, 90)}
    </div>
    <div class="text-sr-muted">{alert_severity(@delivery)}</div>
    <div :if={is_nil(@delivery.alert_id)} class="text-sr-muted">
      alert no longer available (rendered from snapshot)
    </div>
    <div :if={@delivery.alert_id} class="font-mono text-[11px] text-sr-muted">
      {@delivery.alert_id}
    </div>
    """
  end

  defp snapshot_title(%{alert_snapshot: %{} = snapshot}) do
    snapshot
    |> Map.get("title", Map.get(snapshot, :title, "(no title)"))
    |> to_string()
  end

  defp snapshot_title(_delivery), do: "(no snapshot)"

  defp alert_severity(%{alert_snapshot: %{} = snapshot}) do
    snapshot
    |> Map.get("severity", Map.get(snapshot, :severity, "-"))
    |> to_string()
  end

  defp alert_severity(_delivery), do: "-"
end
