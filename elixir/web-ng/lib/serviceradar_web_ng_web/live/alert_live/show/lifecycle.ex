defmodule ServiceRadarWebNGWeb.AlertLive.Show.Lifecycle do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.AlertActions

  attr :alert_record, :map, default: nil
  attr :action_states, :map, required: true
  attr :snoozed?, :boolean, default: false
  attr :snooze_duration, :string, required: true
  attr :snooze_custom_minutes, :string, default: ""
  attr :can_manage?, :boolean, default: false
  attr :timezone, :string, required: true

  def alert_lifecycle_bar(assigns) do
    assigns =
      assigns
      |> assign(:snooze_options, AlertActions.snooze_options())
      |> assign(:custom_value, AlertActions.custom_snooze_value())
      |> assign(:min_minutes, AlertActions.min_custom_snooze_minutes())
      |> assign(:max_minutes, AlertActions.max_custom_snooze_minutes())
      |> assign(:acknowledgement, acknowledgement_summary(assigns.alert_record))
      |> assign(:snooze_until, snooze_until_display(assigns.alert_record))
      |> assign(:acknowledge_state, Map.get(assigns.action_states, :acknowledge))
      |> assign(:snooze_state, Map.get(assigns.action_states, :snooze))
      |> assign(:unsnooze_state, Map.get(assigns.action_states, :unsnooze))
      |> assign(:resolve_state, Map.get(assigns.action_states, :resolve))

    ~H"""
    <div
      :if={is_map(@alert_record)}
      class="flex flex-wrap items-center gap-x-4 gap-y-2 border-b border-sr-line bg-sr-subtle/20 px-4 py-3 sm:px-6"
    >
      <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
        <%!--
          "Snoozed" is a derived condition, not a status: the state machine has
          no such state. It is rendered as its own badge so it can never be
          mistaken for one.
        --%>
        <.ui_badge :if={@snoozed?} variant="warning" size="xs">
          Snoozed until
          <.user_time
            id="alert-snooze-until-time"
            value={@snooze_until}
            timezone={@timezone}
            style={:full}
            fallback="—"
            class="font-mono text-[11px]"
          />
        </.ui_badge>

        <div :if={@acknowledgement} class="flex min-w-0 flex-wrap items-center gap-1.5">
          <.ui_badge variant={@acknowledgement.variant} size="xs" title={@acknowledgement.title}>
            {@acknowledgement.kind_label}
          </.ui_badge>
          <span class="truncate font-sans text-xs text-sr-muted">
            Acknowledged by <span class="text-sr-ink">{@acknowledgement.actor}</span>
            <span :if={@acknowledgement.at} class="inline-flex items-center gap-1">
              on
              <.user_time
                id="alert-acknowledged-time"
                value={@acknowledgement.at}
                timezone={@timezone}
                style={:full}
                fallback="—"
                class="font-mono text-[11px]"
              />
            </span>
          </span>
        </div>
      </div>

      <div
        :if={@can_manage?}
        class="flex flex-wrap items-center gap-1.5 sm:ml-auto"
        role="group"
        aria-label="Alert lifecycle actions"
      >
        <.ui_button
          type="button"
          variant="primary"
          size="xs"
          phx-click="alert_acknowledge"
          disabled={not @acknowledge_state.enabled?}
          title={@acknowledge_state.reason}
          aria-label={control_label("Acknowledge alert", @acknowledge_state)}
        >
          Acknowledge
        </.ui_button>

        <form
          id="alert-snooze-form"
          phx-submit="alert_snooze"
          phx-change="alert_snooze_duration"
          class="flex flex-wrap items-center gap-1.5"
        >
          <label for="alert-snooze-duration" class="sr-only">Snooze duration</label>
          <select
            id="alert-snooze-duration"
            name="duration"
            disabled={not @snooze_state.enabled?}
            class={ui_field_class(size: "xs", class: "w-auto")}
          >
            <option
              :for={option <- @snooze_options}
              value={option.value}
              selected={option.value == @snooze_duration}
            >
              {option.label}
            </option>
            <option value={@custom_value} selected={@custom_value == @snooze_duration}>
              Custom
            </option>
          </select>

          <label :if={@snooze_duration == @custom_value} for="alert-snooze-minutes" class="sr-only">
            Snooze minutes ({@min_minutes} to {@max_minutes})
          </label>
          <input
            :if={@snooze_duration == @custom_value}
            id="alert-snooze-minutes"
            type="number"
            name="custom_minutes"
            value={@snooze_custom_minutes}
            min={@min_minutes}
            max={@max_minutes}
            step="1"
            placeholder="minutes"
            disabled={not @snooze_state.enabled?}
            class={ui_field_class(size: "xs", class: "w-24")}
          />

          <.ui_button
            type="submit"
            variant="outline"
            size="xs"
            disabled={not @snooze_state.enabled?}
            title={@snooze_state.reason}
            aria-label={control_label("Snooze alert", @snooze_state)}
          >
            Snooze
          </.ui_button>
        </form>

        <.ui_button
          :if={@unsnooze_state.enabled?}
          type="button"
          variant="ghost"
          size="xs"
          phx-click="alert_unsnooze"
          aria-label="Clear the snooze on this alert"
        >
          Clear snooze
        </.ui_button>

        <.ui_button
          type="button"
          variant="outline"
          size="xs"
          phx-click="alert_resolve"
          disabled={not @resolve_state.enabled?}
          title={@resolve_state.reason}
          aria-label={control_label("Resolve alert", @resolve_state)}
          data-confirm="Resolve this alert? Pending notifications for it stop."
        >
          Resolve
        </.ui_button>
      </div>
    </div>
    """
  end

  defp control_label(label, %{enabled?: false, reason: reason}) when is_binary(reason),
    do: label <> " (unavailable: " <> reason <> ")"

  defp control_label(label, _state), do: label

  # `acknowledged_by_user_id` is a real foreign key. A row without it but with
  # the free-text `acknowledged_by` was acknowledged by an external principal -
  # someone who clicked an emailed action link - and is labelled as such rather
  # than presented as a platform user.
  defp acknowledgement_summary(%{acknowledged_at: %DateTime{} = at} = alert) do
    user_id = Map.get(alert, :acknowledged_by_user_id)
    free_text = Map.get(alert, :acknowledged_by)

    if is_binary(user_id) do
      %{
        kind_label: "Platform user",
        variant: "info",
        title: "Acknowledged by a ServiceRadar user account",
        actor: display_actor(free_text, user_id),
        at: at
      }
    else
      %{
        kind_label: "External principal",
        variant: "outline",
        title: "Acknowledged outside ServiceRadar, through a signed action link",
        actor: display_actor(free_text, nil),
        at: at
      }
    end
  end

  defp acknowledgement_summary(_alert), do: nil

  defp display_actor(free_text, _user_id) when is_binary(free_text) and free_text != "", do: free_text

  defp display_actor(_free_text, user_id) when is_binary(user_id), do: "user " <> String.slice(user_id, 0, 8)

  defp display_actor(_free_text, _user_id), do: "unknown"

  defp snooze_until_display(%{snooze_until: %DateTime{} = until}), do: until
  defp snooze_until_display(_alert), do: nil

  attr :alert_id, :string, required: true
  attr :deliveries, :list, default: []
  attr :counts, :map, required: true
  attr :error, :string, default: nil
  attr :timezone, :string, required: true

  def notification_history(assigns) do
    assigns = assign(assigns, :delivery_log_href, AlertActions.delivery_log_path(assigns.alert_id))

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface shadow-sr-surface">
      <div class="flex flex-wrap items-center justify-between gap-2 border-b border-sr-line bg-sr-subtle/30 px-4 py-2.5">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Notifications
        </span>
        <div class="flex flex-wrap items-center gap-1.5">
          <.ui_badge variant="ghost" size="xs">{@counts.total} recorded</.ui_badge>
          <.ui_badge :if={@counts.sent > 0} variant="success" size="xs">
            {@counts.sent} sent
          </.ui_badge>
          <.ui_badge :if={@counts.suppressed > 0} variant="warning" size="xs">
            {@counts.suppressed} suppressed
          </.ui_badge>
          <.ui_badge :if={@counts.pending > 0} variant="info" size="xs">
            {@counts.pending} pending retry
          </.ui_badge>
          <.ui_badge :if={@counts.failed > 0} variant="error" size="xs">
            {@counts.failed} failed
          </.ui_badge>
          <.ui_badge
            :if={@counts.test > 0}
            variant="outline"
            size="xs"
            title="Test sends are not counted"
          >
            {@counts.test} test (not counted)
          </.ui_badge>
          <.ui_button href={@delivery_log_href} size="xs" variant="ghost">
            Delivery log
          </.ui_button>
        </div>
      </div>

      <div :if={@error} class="px-4 py-3">
        <div class={ui_alert_class(variant: "warning")}>
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
          <p>{@error}</p>
        </div>
      </div>

      <p :if={is_nil(@error) and @deliveries == []} class="px-4 py-4 text-sm text-sr-muted">
        No notification was recorded for this alert. Nothing was sent and nothing was withheld.
      </p>

      <div :if={is_nil(@error) and @deliveries != []} class="sr-ui-table-shell">
        <table class={ui_table_class(size: "xs", class: "w-full")}>
          <thead>
            <tr>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted">State</th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted">Why</th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted">Channel</th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted">Step</th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted">Attempts</th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted">Recorded</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={{delivery, delivery_idx} <- Enum.with_index(@deliveries)}
              class={[
                "align-top",
                AlertActions.test_delivery?(delivery) && "bg-sr-subtle/30 italic"
              ]}
            >
              <td class="whitespace-nowrap">
                <div class="flex flex-wrap items-center gap-1">
                  <.ui_badge variant={AlertActions.delivery_state_variant(delivery.state)} size="xs">
                    {AlertActions.delivery_state_label(delivery.state)}
                  </.ui_badge>
                  <.ui_badge :if={AlertActions.test_delivery?(delivery)} variant="outline" size="xs">
                    Test send
                  </.ui_badge>
                </div>
              </td>
              <td class="text-xs text-sr-ink">
                <div>{delivery_reason(delivery)}</div>
                <div :if={delivery.error_class} class="mt-0.5 font-mono text-[11px] text-sr-muted">
                  {delivery.error_class}
                </div>
                <div :if={delivery.error_message} class="mt-0.5 break-words text-[11px] text-sr-muted">
                  {delivery.error_message}
                </div>
              </td>
              <td class="whitespace-nowrap font-mono text-[11px] text-sr-ink">
                {delivery_channel(delivery)}
              </td>
              <td class="whitespace-nowrap text-xs text-sr-muted">
                {delivery_step(delivery)}
              </td>
              <td class="whitespace-nowrap text-xs text-sr-muted">
                {delivery.attempt_count}/{delivery.max_attempts}
                <div :if={delivery.next_attempt_at} class="inline-flex items-center gap-1 text-[11px]">
                  next
                  <.user_time
                    id={"alert-delivery-#{delivery_time_key(delivery, delivery_idx)}-next-attempt-time"}
                    value={delivery.next_attempt_at}
                    timezone={@timezone}
                    style={:full}
                    fallback="—"
                  />
                </div>
              </td>
              <td class="whitespace-nowrap font-mono text-[11px] text-sr-muted">
                <.user_time
                  id={"alert-delivery-#{delivery_time_key(delivery, delivery_idx)}-recorded-time"}
                  value={delivery_timestamp(delivery)}
                  timezone={@timezone}
                  style={:full}
                  fallback="—"
                />
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp delivery_reason(%{state: :suppressed, suppression_reason: reason}) do
    AlertActions.suppression_reason_label(reason) || "Suppressed"
  end

  defp delivery_reason(%{state: :sent}), do: "Delivered"
  defp delivery_reason(%{state: :skipped}), do: "Skipped before dispatch"
  defp delivery_reason(%{state: :pending}), do: "Awaiting its next attempt"
  defp delivery_reason(%{state: :dispatching}), do: "In flight"
  defp delivery_reason(%{state: :failed}), do: "Terminal failure"
  defp delivery_reason(%{state: :expired}), do: "Expired before delivery"
  defp delivery_reason(%{state: :cancelled}), do: "Cancelled"
  defp delivery_reason(_delivery), do: "-"

  defp delivery_channel(%{channel: %{name: name}}) when is_binary(name) and name != "", do: name

  defp delivery_channel(%{channel_id: id}) when is_binary(id), do: String.slice(id, 0, 8)

  defp delivery_channel(_delivery), do: "-"

  defp delivery_step(%{step_number: step}) when is_integer(step), do: "step #{step}"
  defp delivery_step(_delivery), do: "-"

  defp delivery_timestamp(delivery) do
    Map.get(delivery, :finished_at) || Map.get(delivery, :started_at) ||
      Map.get(delivery, :queued_at) || Map.get(delivery, :last_evaluated_at) ||
      Map.get(delivery, :inserted_at)
  end

  defp delivery_time_key(%{id: id}, _idx) when is_binary(id), do: id
  defp delivery_time_key(_delivery, idx), do: "row-#{idx}"
end
